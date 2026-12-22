import AppKit
import Foundation
import Network
import UntitledCore
import os

enum WeChatSocketMessage: Sendable {
    case data(Data)
    case text(String)
}

protocol WeChatWebSocketConnection: AnyObject, Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> WeChatSocketMessage
    func sendPing(timeout: Duration) async throws
    func close()
}

protocol WeChatASRTransport: AnyObject, Sendable {
    func performHTTP(_ request: URLRequest) async throws -> (Data, Int)
    func openWebSocket(_ request: URLRequest) async throws -> any WeChatWebSocketConnection
    func invalidate()
    /// Switches from direct connections to the system proxy after a transport-level failure.
    /// Returns true only when this call changed the route; fakes and already-switched transports return false.
    func activateSystemProxyFallback() -> Bool
    var isUsingSystemProxyFallback: Bool { get }
}

extension WeChatASRTransport {
    func activateSystemProxyFallback() -> Bool { false }
    var isUsingSystemProxyFallback: Bool { false }
}

private final class WeChatStrictDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Resolves a checked continuation exactly once. URLSession's WebSocket ping
/// completion can race with an explicit close/timeout, so every callback path
/// must pass through this gate before touching Swift's continuation state.
final class WeChatContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    init() {}

    @discardableResult
    func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func resume(with error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}

private enum WeChatSocketPingError: LocalizedError {
    case timedOut

    var errorDescription: String? {
        "微信语音连接心跳超时。"
    }
}

private final class WeChatPingTimeoutTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func install(_ task: Task<Void, Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }
}

private final class URLSessionWeChatSocket: WeChatWebSocketConnection {
    private let task: URLSessionWebSocketTask

    init(_ task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> WeChatSocketMessage {
        switch try await task.receive() {
        case .data(let data):
            return .data(data)
        case .string(let text):
            return .text(text)
        @unknown default:
            return .data(Data())
        }
    }

    func sendPing(timeout: Duration) async throws {
        let gate = WeChatContinuationGate()
        let timeoutTask = WeChatPingTimeoutTask()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard gate.install(continuation) else { return }
                let deadlineTask = Task { [weak self] in
                    do {
                        try await ContinuousClock().sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    gate.resume(with: WeChatSocketPingError.timedOut)
                    self?.close()
                }
                timeoutTask.install(deadlineTask)
                self.task.sendPing { error in
                    timeoutTask.cancel()
                    gate.resume(with: error)
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            gate.cancel()
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

final class URLSessionWeChatTransport: WeChatASRTransport {
    private let directSession: URLSession
    private let proxySession: URLSession
    private let usesSystemProxy = OSAllocatedUnfairLock(initialState: false)

    static func makeConfiguration(bypassSystemProxy: Bool) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        if bypassSystemProxy {
            // WeType/WeChat is a pre-connect service; routing it through a local
            // system proxy adds 3x-10x latency to every handshake and packet.
            configuration.connectionProxyDictionary = [:]
        }
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = TimeInterval(DoubaoASRLimits.maximumSeconds + 30)
        return configuration
    }

    init() {
        self.directSession = URLSession(
            configuration: Self.makeConfiguration(bypassSystemProxy: true),
            delegate: WeChatStrictDelegate(),
            delegateQueue: nil
        )
        self.proxySession = URLSession(
            configuration: Self.makeConfiguration(bypassSystemProxy: false),
            delegate: WeChatStrictDelegate(),
            delegateQueue: nil
        )
    }

    /// Test seam: lets URLProtocol stubs verify which route serves each request.
    init(directSession: URLSession, proxySession: URLSession) {
        self.directSession = directSession
        self.proxySession = proxySession
    }

    private var isUsingSystemProxy: Bool {
        usesSystemProxy.withLock { $0 }
    }

    var isUsingSystemProxyFallback: Bool { isUsingSystemProxy }

    @discardableResult
    func activateSystemProxyFallback() -> Bool {
        usesSystemProxy.withLock { value in
            guard !value else { return false }
            value = true
            return true
        }
    }

    private static func isFallbackEligible(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }
        guard let urlError = error as? URLError else {
            // URLSession can surface wrapped transport errors as NSError.
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else { return false }
            return nsError.code != NSURLErrorCancelled
        }
        return urlError.code != .cancelled
    }

    private func performHTTP(_ request: URLRequest, using session: URLSession) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WeChatASRStandbyPool.serviceError
        }
        return (data, http.statusCode)
    }

    func performHTTP(_ request: URLRequest) async throws -> (Data, Int) {
        if !isUsingSystemProxy {
            do {
                return try await performHTTP(request, using: directSession)
            } catch {
                guard Self.isFallbackEligible(error) else {
                    throw error
                }
                activateSystemProxyFallback()
            }
        }
        return try await performHTTP(request, using: proxySession)
    }

    func openWebSocket(_ request: URLRequest) async throws -> any WeChatWebSocketConnection {
        let session = isUsingSystemProxy ? proxySession : directSession
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = DoubaoASRLimits.messageBytes
        task.resume()
        return URLSessionWeChatSocket(task)
    }

    func invalidate() {
        directSession.invalidateAndCancel()
        proxySession.invalidateAndCancel()
    }
}

/// Owns a single `openNotify`-ACKed WebSocket connection and its lone receive loop.
/// Can sit safely in standby (reporting unexpected drops) and then attach atomically to an active dictation worker.
actor WeChatNotifyChannel {
    private let socket: any WeChatWebSocketConnection
    private var readerTask: Task<Void, Never>?
    private var onMessage: (@Sendable (Data) -> Void)?
    private var onError: (@Sendable (Error) -> Void)?
    private var onStandbyDisconnect: (@Sendable () -> Void)?
    private var closed = false
    let openedAt: ContinuousClock.Instant

    init(
        socket: any WeChatWebSocketConnection,
        openedAt: ContinuousClock.Instant = .now,
        onStandbyDisconnect: (@Sendable () -> Void)? = nil
    ) {
        self.socket = socket
        self.openedAt = openedAt
        self.onStandbyDisconnect = onStandbyDisconnect
    }

    var isAlive: Bool { !closed }

    func startReading() {
        guard !closed, readerTask == nil else { return }
        let activeSocket = socket
        readerTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await activeSocket.receive()
                    try Task.checkCancellation()
                    guard let self else { return }
                    if case .data(let frameData) = message {
                        await self.dispatchMessage(frameData)
                    }
                    if await !self.isAlive { return }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.handleReadError(error)
            }
        }
    }

    /// Atomically binds the channel to an active dictation worker. Returns false if already closed.
    func attach(
        onMessage: @escaping @Sendable (Data) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) -> Bool {
        guard !closed else { return false }
        self.onStandbyDisconnect = nil
        self.onMessage = onMessage
        self.onError = onError
        return true
    }

    func ping(timeout: Duration = .seconds(5)) async -> Bool {
        guard !closed else { return false }
        do {
            try await socket.sendPing(timeout: timeout)
            return !closed
        } catch {
            close()
            return false
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        readerTask?.cancel()
        readerTask = nil
        onMessage = nil
        onError = nil
        onStandbyDisconnect = nil
        socket.close()
    }

    private func dispatchMessage(_ data: Data) {
        guard !closed else { return }
        onMessage?(data)
    }

    private func handleReadError(_ error: Error) {
        guard !closed else { return }
        let errorHandler = onError
        let standbyHandler = onStandbyDisconnect
        close()
        if let errorHandler {
            errorHandler(error)
        } else {
            standbyHandler?()
        }
    }
}

enum WeChatStandbyStatus: Equatable, Sendable {
    case off
    case warming
    case ready
    case waitingRetry

    var label: String {
        switch self {
        case .off: "未开启"
        case .warming: "预热中…"
        case .ready: "已就绪"
        case .waitingRetry: "等待重试"
        }
    }
}

struct WeChatCheckedOutResources: Sendable {
    let transport: any WeChatASRTransport
    let credentials: WeChatBootstrapCredentials?
    let standbyChannel: WeChatNotifyChannel?
}

/// Manages WeChat ASR's reusable ephemeral HTTP/WS transport, in-memory anonymous credentials (Option A),
/// and optional user-enabled standby `openNotify` pre-warming (Option C).
///
/// Resource budget:
/// - At most 1 shared ephemeral `URLSession` (`httpMaximumConnectionsPerHost = 4`).
/// - At most 1 anonymous `WeChatBootstrapCredentials` value in memory (TTL 900s).
/// - When fast-wake is OFF: 0 background tasks, 0 timers, 0 standby sockets.
/// - When fast-wake is ON: at most 1 standby WebSocket + 1 bounded low-frequency maintenance task
///   (45s keepalive ping, 10m socket recycle, 12m credential refresh, exponential backoff on failure).
actor WeChatASRStandbyPool {
    static let shared = WeChatASRStandbyPool()

    static var serviceError: PluginError {
        .network("微信语音服务暂时不可用，请检查网络后重试，或在语音输入设置中切换为豆包。")
    }

    private let makeTransport: @Sendable () -> any WeChatASRTransport
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private let credentialTTL: Duration
    private let refreshAge: Duration
    private let pingInterval: Duration
    private let maxSocketAge: Duration
    private let rapidDisconnectThreshold: Duration
    private let backoffSchedule: [Duration]
    private let openNotifyTimeout: Duration
    private let pingTimeout: Duration
    private let reconnectGraceDelay: Duration

    private var fastWakeEnabled = false
    private var networkAvailable = true
    private var systemSleeping = false
    private var activeSessionCount = 0
    private var poolEpoch: UInt64 = 0

    private var transport: (any WeChatASRTransport)?
    private var credentials: WeChatBootstrapCredentials?
    private var standbyChannel: WeChatNotifyChannel?

    private var warmTask: Task<Bool, Never>?
    private var warmWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var maintenanceTask: Task<Void, Never>?
    private var consecutiveFailures = 0

    private var status: WeChatStandbyStatus = .off
    private var statusObservers: [UUID: @Sendable (WeChatStandbyStatus) -> Void] = [:]

    init(
        makeTransport: @escaping @Sendable () -> any WeChatASRTransport = { URLSessionWeChatTransport() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) },
        credentialTTL: Duration = .seconds(WeChatASRProtocol.sessionCacheTTLSeconds),
        refreshAge: Duration = .seconds(WeChatASRProtocol.standbyCredentialRefreshSeconds),
        pingInterval: Duration = .seconds(WeChatASRProtocol.standbyPingIntervalSeconds),
        maxSocketAge: Duration = .seconds(WeChatASRProtocol.standbyMaxSocketAgeSeconds),
        rapidDisconnectThreshold: Duration = .seconds(WeChatASRProtocol.standbyRapidDisconnectSeconds),
        backoffSchedule: [Duration] = WeChatASRProtocol.standbyBackoffSeconds.map { .seconds($0) },
        openNotifyTimeout: Duration = .seconds(8),
        pingTimeout: Duration = .seconds(5),
        reconnectGraceDelay: Duration = .seconds(1)
    ) {
        self.makeTransport = makeTransport
        self.now = now
        self.sleep = sleep
        self.credentialTTL = credentialTTL
        self.refreshAge = refreshAge
        self.pingInterval = pingInterval
        self.maxSocketAge = maxSocketAge
        self.rapidDisconnectThreshold = rapidDisconnectThreshold
        self.backoffSchedule = backoffSchedule.isEmpty ? [.seconds(5)] : backoffSchedule
        self.openNotifyTimeout = openNotifyTimeout
        self.pingTimeout = pingTimeout
        self.reconnectGraceDelay = reconnectGraceDelay
    }

    func currentStatus() -> WeChatStandbyStatus { status }

    func hasValidCredentials() -> Bool {
        credentials?.isValid(at: now(), ttl: credentialTTL) == true
    }

    func hasAliveStandbyChannel() async -> Bool {
        guard let channel = standbyChannel else { return false }
        return await channel.isAlive
    }

    func hasActiveTransport() -> Bool {
        transport != nil
    }

    func pingStandbyForTesting() async -> Bool {
        guard let channel = standbyChannel else { return false }
        return await channel.ping(timeout: pingTimeout)
    }

    func addStatusObserver(_ observer: @escaping @Sendable (WeChatStandbyStatus) -> Void) -> UUID {
        let id = UUID()
        statusObservers[id] = observer
        observer(status)
        return id
    }

    func removeStatusObserver(_ id: UUID) {
        statusObservers.removeValue(forKey: id)
    }

    /// Configures Option C background pre-warming.
    func setFastWakeEnabled(_ enabled: Bool) async {
        if enabled == fastWakeEnabled {
            if enabled && activeSessionCount == 0 && !systemSleeping && networkAvailable
                && maintenanceTask == nil && standbyChannel == nil {
                startMaintenanceLoop()
            }
            return
        }
        fastWakeEnabled = enabled
        if enabled {
            consecutiveFailures = 0
            if activeSessionCount == 0 && !systemSleeping {
                if networkAvailable {
                    updateStatus(standbyChannel != nil ? .ready : .warming)
                    startMaintenanceLoop()
                } else {
                    updateStatus(.waitingRetry)
                }
            }
        } else {
            poolEpoch &+= 1
            cancelBackgroundWork()
            await closeStandbyChannel()
            if activeSessionCount == 0 {
                invalidateTransport()
            }
            consecutiveFailures = 0
            updateStatus(.off)
        }
    }

    func setSystemSleeping(_ sleeping: Bool) async {
        guard sleeping != systemSleeping else { return }
        systemSleeping = sleeping
        if sleeping {
            poolEpoch &+= 1
            cancelBackgroundWork()
            await closeStandbyChannel()
            if activeSessionCount == 0 {
                invalidateTransport()
            }
            if fastWakeEnabled {
                updateStatus(.waitingRetry)
            }
        } else if fastWakeEnabled && networkAvailable && activeSessionCount == 0 {
            consecutiveFailures = 0
            updateStatus(.warming)
            startMaintenanceLoop(initialDelay: reconnectGraceDelay)
        }
    }

    func setNetworkAvailable(_ available: Bool, pathChanged: Bool) async {
        let wasAvailable = networkAvailable
        networkAvailable = available
        if !available {
            poolEpoch &+= 1
            cancelBackgroundWork()
            await closeStandbyChannel()
            if activeSessionCount == 0 {
                invalidateTransport()
            }
            if fastWakeEnabled {
                updateStatus(.waitingRetry)
            }
            return
        }
        if pathChanged && activeSessionCount == 0 {
            poolEpoch &+= 1
            cancelBackgroundWork()
            await closeStandbyChannel()
            invalidateTransport()
        }
        if fastWakeEnabled && !systemSleeping && activeSessionCount == 0 {
            if !wasAvailable || pathChanged || (maintenanceTask == nil && standbyChannel == nil) {
                consecutiveFailures = 0
                updateStatus(.warming)
                startMaintenanceLoop()
            }
        }
    }

    /// Immediately cancels all tasks, closes standby socket, invalidates transport, and optionally clears credentials.
    func teardown(clearCredentials: Bool, disableFastWake: Bool = true) async {
        poolEpoch &+= 1
        if disableFastWake {
            fastWakeEnabled = false
        }
        cancelBackgroundWork()
        await closeStandbyChannel()
        if activeSessionCount == 0 {
            invalidateTransport()
        }
        if clearCredentials {
            credentials = nil
        }
        consecutiveFailures = 0
        updateStatus(fastWakeEnabled ? .waitingRetry : .off)
    }

    /// Checks out shared transport, cached credentials, and any warm standby channel for an active dictation.
    /// Joins any in-flight single-flight warm task (cancellably) so a launch-time or post-utterance warm is never duplicated.
    func checkout() async throws -> WeChatCheckedOutResources {
        try Task.checkCancellation()
        activeSessionCount += 1
        maintenanceTask?.cancel()
        maintenanceTask = nil

        do {
            if fastWakeEnabled, standbyChannel == nil, warmTask != nil {
                try await awaitInFlightWarm()
            }
            try Task.checkCancellation()

            let activeTransport = ensureTransport()
            let currentNow = now()

            var validCredentials: WeChatBootstrapCredentials?
            if let existing = credentials, existing.isValid(at: currentNow, ttl: credentialTTL) {
                validCredentials = existing
            } else {
                credentials = nil
                await closeStandbyChannel()
            }

            var readyChannel: WeChatNotifyChannel?
            if let existingChannel = standbyChannel {
                standbyChannel = nil
                if validCredentials != nil, await existingChannel.isAlive {
                    readyChannel = existingChannel
                } else {
                    await existingChannel.close()
                }
            }

            return WeChatCheckedOutResources(
                transport: activeTransport,
                credentials: validCredentials,
                standbyChannel: readyChannel
            )
        } catch {
            activeSessionCount = max(0, activeSessionCount - 1)
            resumeMaintenanceIfEligible(afterFailure: false)
            throw error
        }
    }

    /// Releases the active dictation lease, updating cached credentials and re-arming standby if fast-wake is enabled.
    func release(
        credentials updatedCredentials: WeChatBootstrapCredentials?,
        invalidateCredentials: Bool,
        transportFailed: Bool
    ) async {
        activeSessionCount = max(0, activeSessionCount - 1)

        if invalidateCredentials {
            credentials = nil
            await closeStandbyChannel()
        } else if let updatedCredentials, updatedCredentials.isValid(at: now(), ttl: credentialTTL) {
            credentials = updatedCredentials
        }

        if transportFailed && activeSessionCount == 0 {
            invalidateTransport()
        }

        resumeMaintenanceIfEligible(afterFailure: invalidateCredentials || transportFailed)
    }

    /// Explicitly stores credentials (used by tests or migration helpers).
    func storeCredentialsForTesting(_ credentials: WeChatBootstrapCredentials) {
        self.credentials = credentials
    }

    // MARK: - Protocol Execution (Shared by Standby Pre-Warming & Active Dictation)

    func bootstrap(using activeTransport: any WeChatASRTransport, attempts: Int = 2) async throws -> WeChatBootstrapCredentials {
        var lastError: Error = Self.serviceError
        for _ in 0..<max(1, attempts) {
            try Task.checkCancellation()
            do {
                let deviceCode = try WeChatSigning.generateEphemeralDeviceCode()
                let clockSkewMs = try await Self.syncTimestamp(
                    scene: 1,
                    uin: 0,
                    taskID: 1,
                    currentSkewMs: 0,
                    using: activeTransport
                )

                let pair1 = try WeChatSecp128r1.generateKeyPair()
                let oauth1 = try await Self.oauthHandshake(
                    scene: 1,
                    keyPair: pair1,
                    serverPublicKeyHex: "",
                    deviceCode: deviceCode,
                    uin: 0,
                    renew: false,
                    timestampMs: Self.nowMs(skewMs: clockSkewMs),
                    using: activeTransport
                )
                let scene1AES = try WeChatSecp128r1.sharedAESKey(
                    privateKey: pair1.privateKey,
                    serverPublicKeyHex: oauth1.serverPublicKeyHex
                )
                let uin = try await Self.genUin(
                    scene: 1,
                    deviceCode: deviceCode,
                    serverPublicKeyHex: oauth1.serverPublicKeyHex,
                    genToken: oauth1.genToken,
                    aesKey: scene1AES,
                    timestampMs: Self.nowMs(skewMs: clockSkewMs),
                    using: activeTransport
                )

                let pair2 = try WeChatSecp128r1.generateKeyPair()
                let oauth2 = try await Self.oauthHandshake(
                    scene: 2,
                    keyPair: pair2,
                    serverPublicKeyHex: "",
                    deviceCode: deviceCode,
                    uin: uin,
                    renew: false,
                    timestampMs: Self.nowMs(skewMs: clockSkewMs),
                    using: activeTransport
                )
                var scene2AES = try WeChatSecp128r1.sharedAESKey(
                    privateKey: pair2.privateKey,
                    serverPublicKeyHex: oauth2.serverPublicKeyHex
                )

                if let renew2 = try? await Self.oauthHandshake(
                    scene: 2,
                    keyPair: pair2,
                    serverPublicKeyHex: oauth2.serverPublicKeyHex,
                    deviceCode: deviceCode,
                    uin: uin,
                    renew: true,
                    timestampMs: Self.nowMs(skewMs: clockSkewMs),
                    using: activeTransport
                ) {
                    scene2AES = try WeChatSecp128r1.sharedAESKey(
                        privateKey: pair2.privateKey,
                        serverPublicKeyHex: renew2.serverPublicKeyHex
                    )
                }

                return WeChatBootstrapCredentials(
                    uin: uin,
                    scene1AESKey: scene1AES,
                    scene2AESKey: scene2AES,
                    clockSkewMs: clockSkewMs,
                    createdAt: now()
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    func openNotifyChannel(
        credentials: WeChatBootstrapCredentials,
        using activeTransport: any WeChatASRTransport,
        onStandbyDisconnect: (@Sendable () -> Void)? = nil
    ) async throws -> WeChatNotifyChannel {
        let usedProxyRoute = activeTransport.isUsingSystemProxyFallback
        do {
            return try await openNotifyChannelOnce(
                credentials: credentials,
                using: activeTransport,
                onStandbyDisconnect: onStandbyDisconnect
            )
        } catch {
            // A direct WebSocket handshake/ACK can fail on networks that route WSS through
            // the system proxy. Retry once through that route before surfacing the error.
            guard !Task.isCancelled,
                  !(error is CancellationError),
                  !(error is PluginError),
                  !usedProxyRoute,
                  activeTransport.activateSystemProxyFallback() || activeTransport.isUsingSystemProxyFallback else {
                throw error
            }
            return try await openNotifyChannelOnce(
                credentials: credentials,
                using: activeTransport,
                onStandbyDisconnect: onStandbyDisconnect
            )
        }
    }

    private func openNotifyChannelOnce(
        credentials: WeChatBootstrapCredentials,
        using activeTransport: any WeChatASRTransport,
        onStandbyDisconnect: (@Sendable () -> Void)?
    ) async throws -> WeChatNotifyChannel {
        let wsRequest = WeChatASRProtocol.buildWebSocketRequest(timeout: 8)
        let openFrame = try WeChatASRProtocol.buildOpenNotifyWSFrame(credentials: credentials)
        let socket = try await activeTransport.openWebSocket(wsRequest)
        let timeoutDuration = openNotifyTimeout
        let timeoutTask = Task {
            do {
                try await ContinuousClock().sleep(for: timeoutDuration)
                guard !Task.isCancelled else { return }
                socket.close()
            } catch {}
        }
        defer { timeoutTask.cancel() }

        do {
            try await socket.send(openFrame)
            let ackMessage = try await socket.receive()
            guard case .data(let ackData) = ackMessage,
                  let status = try WeChatASRProtocol.parseWSAckStatus(ackData),
                  status == 200 else {
                socket.close()
                throw Self.serviceError
            }
            let channel = WeChatNotifyChannel(
                socket: socket,
                openedAt: now(),
                onStandbyDisconnect: onStandbyDisconnect
            )
            await channel.startReading()
            return channel
        } catch {
            socket.close()
            throw error
        }
    }

    // MARK: - Maintenance & Single-Flight Warm

    private func resumeMaintenanceIfEligible(afterFailure: Bool) {
        guard fastWakeEnabled, !systemSleeping, networkAvailable, activeSessionCount == 0 else { return }
        if afterFailure {
            let index = min(consecutiveFailures, max(0, backoffSchedule.count - 1))
            let delay = backoffSchedule[index]
            consecutiveFailures = min(consecutiveFailures + 1, backoffSchedule.count)
            updateStatus(.waitingRetry)
            startMaintenanceLoop(initialDelay: delay)
        } else {
            consecutiveFailures = 0
            updateStatus(standbyChannel != nil ? .ready : .warming)
            startMaintenanceLoop()
        }
    }

    private func startMaintenanceLoop(initialDelay: Duration? = nil) {
        maintenanceTask?.cancel()
        let capturedEpoch = poolEpoch
        maintenanceTask = Task { [weak self] in
            guard let self else { return }
            await self.runMaintenanceLoop(epoch: capturedEpoch, initialDelay: initialDelay)
        }
    }

    private func runMaintenanceLoop(epoch: UInt64, initialDelay: Duration?) async {
        if let initialDelay, initialDelay > .zero {
            do {
                try await sleep(initialDelay)
            } catch {
                return
            }
        }
        while !Task.isCancelled && poolEpoch == epoch && fastWakeEnabled && !systemSleeping && networkAvailable && activeSessionCount == 0 {
            let currentNow = now()
            let needsCredentialRefresh = credentials.map { !$0.isValid(at: currentNow, ttl: refreshAge) } ?? true
            let needsSocketRefresh: Bool
            if let existing = standbyChannel, await existing.isAlive {
                needsSocketRefresh = existing.openedAt.duration(to: currentNow) >= maxSocketAge || needsCredentialRefresh
            } else {
                needsSocketRefresh = true
            }

            if needsCredentialRefresh || needsSocketRefresh {
                if standbyChannel == nil {
                    updateStatus(.warming)
                }
                let warmed = await performSingleFlightWarm(forceBootstrap: needsCredentialRefresh)
                guard !Task.isCancelled, poolEpoch == epoch, fastWakeEnabled, !systemSleeping, networkAvailable, activeSessionCount == 0 else {
                    return
                }
                if !warmed {
                    let index = min(consecutiveFailures, max(0, backoffSchedule.count - 1))
                    let delay = backoffSchedule[index]
                    consecutiveFailures = min(consecutiveFailures + 1, backoffSchedule.count)
                    updateStatus(.waitingRetry)
                    do { try await sleep(delay) } catch { return }
                    continue
                }
                updateStatus(.ready)
            }

            let waitDuration = nextMaintenanceSleepDuration()
            do {
                try await sleep(waitDuration)
            } catch {
                return
            }
            guard !Task.isCancelled, poolEpoch == epoch, fastWakeEnabled, !systemSleeping, networkAvailable, activeSessionCount == 0 else {
                return
            }

            if let channel = standbyChannel {
                let probeNow = now()
                let dueForRecycle = (credentials.map { !$0.isValid(at: probeNow, ttl: refreshAge) } ?? true)
                    || channel.openedAt.duration(to: probeNow) >= maxSocketAge
                if !dueForRecycle {
                    let alive = await channel.ping(timeout: pingTimeout)
                    guard !Task.isCancelled, poolEpoch == epoch, fastWakeEnabled, !systemSleeping, networkAvailable, activeSessionCount == 0 else {
                        return
                    }
                    if alive {
                        consecutiveFailures = 0
                    } else if standbyChannel === channel {
                        standbyChannel = nil
                        updateStatus(.warming)
                    }
                }
            }
        }
    }

    private func nextMaintenanceSleepDuration() -> Duration {
        let currentNow = now()
        var interval = pingInterval
        if let creds = credentials {
            let remainingRefresh = refreshAge - creds.createdAt.duration(to: currentNow)
            if remainingRefresh > .zero && remainingRefresh < interval {
                interval = remainingRefresh
            }
        }
        if let channel = standbyChannel {
            let remainingSocket = maxSocketAge - channel.openedAt.duration(to: currentNow)
            if remainingSocket > .zero && remainingSocket < interval {
                interval = remainingSocket
            }
        }
        return max(interval, .milliseconds(50))
    }

    private func performSingleFlightWarm(forceBootstrap: Bool) async -> Bool {
        if let existingTask = warmTask {
            return await existingTask.value
        }
        let capturedEpoch = poolEpoch
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.executeWarm(epoch: capturedEpoch, forceBootstrap: forceBootstrap)
        }
        warmTask = task
        let succeeded = await task.value
        if warmTask == task {
            warmTask = nil
            resumeAllWarmWaiters()
        }
        return succeeded
    }

    private func executeWarm(epoch: UInt64, forceBootstrap: Bool) async -> Bool {
        guard !Task.isCancelled, poolEpoch == epoch else { return false }
        let activeTransport = ensureTransport()

        do {
            var activeCredentials: WeChatBootstrapCredentials
            var usedCached = false
            if !forceBootstrap, let existing = credentials, existing.isValid(at: now(), ttl: refreshAge) {
                activeCredentials = existing
                usedCached = true
            } else {
                activeCredentials = try await bootstrap(using: activeTransport, attempts: 1)
            }

            try Task.checkCancellation()
            guard poolEpoch == epoch else { return false }

            let openedAt = now()
            let disconnectHandler: @Sendable () -> Void = { [weak self] in
                Task { await self?.handleStandbyChannelDisconnected(epoch: epoch, openedAt: openedAt) }
            }

            let newChannel: WeChatNotifyChannel
            do {
                newChannel = try await openNotifyChannel(
                    credentials: activeCredentials,
                    using: activeTransport,
                    onStandbyDisconnect: disconnectHandler
                )
            } catch {
                guard usedCached, !Task.isCancelled, poolEpoch == epoch else { throw error }
                activeCredentials = try await bootstrap(using: activeTransport, attempts: 1)
                try Task.checkCancellation()
                guard poolEpoch == epoch else { return false }
                newChannel = try await openNotifyChannel(
                    credentials: activeCredentials,
                    using: activeTransport,
                    onStandbyDisconnect: disconnectHandler
                )
            }

            guard !Task.isCancelled, poolEpoch == epoch, (fastWakeEnabled || activeSessionCount > 0) else {
                await newChannel.close()
                return false
            }

            await closeStandbyChannel()
            self.credentials = activeCredentials
            self.standbyChannel = newChannel
            return true
        } catch {
            if !Task.isCancelled, poolEpoch == epoch, activeSessionCount == 0 {
                invalidateTransport()
            }
            return false
        }
    }

    private func handleStandbyChannelDisconnected(epoch: UInt64, openedAt: ContinuousClock.Instant) async {
        guard poolEpoch == epoch else { return }
        if let channel = standbyChannel, await !channel.isAlive {
            standbyChannel = nil
        }
        guard fastWakeEnabled, !systemSleeping, networkAvailable, activeSessionCount == 0 else { return }

        let lifetime = openedAt.duration(to: now())
        if lifetime < rapidDisconnectThreshold {
            // Protect against server immediately closing idle notify sockets: back off exponentially.
            let index = min(consecutiveFailures, max(0, backoffSchedule.count - 1))
            let delay = backoffSchedule[index]
            consecutiveFailures = min(consecutiveFailures + 1, backoffSchedule.count)
            updateStatus(.waitingRetry)
            startMaintenanceLoop(initialDelay: delay)
        } else {
            consecutiveFailures = 0
            updateStatus(.warming)
            startMaintenanceLoop(initialDelay: reconnectGraceDelay)
        }
    }

    private func awaitInFlightWarm() async throws {
        guard warmTask != nil else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if warmTask == nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    warmWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWarmWaiter(waiterID) }
        }
        try Task.checkCancellation()
    }

    private func cancelWarmWaiter(_ id: UUID) {
        if let continuation = warmWaiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }

    private func resumeAllWarmWaiters() {
        let waiters = warmWaiters
        warmWaiters.removeAll(keepingCapacity: false)
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    private func cancelBackgroundWork() {
        maintenanceTask?.cancel()
        maintenanceTask = nil
        warmTask?.cancel()
        warmTask = nil
        resumeAllWarmWaiters()
    }

    private func ensureTransport() -> any WeChatASRTransport {
        if let transport { return transport }
        let created = makeTransport()
        self.transport = created
        return created
    }

    private func invalidateTransport() {
        transport?.invalidate()
        transport = nil
    }

    private func closeStandbyChannel() async {
        let existing = standbyChannel
        standbyChannel = nil
        await existing?.close()
    }

    private func updateStatus(_ next: WeChatStandbyStatus) {
        guard status != next else { return }
        status = next
        for observer in statusObservers.values {
            observer(next)
        }
    }

    // MARK: - Low-Level Handshake Requests

    private static func nowMs(skewMs: Int64) -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000) + skewMs
    }

    private static func syncTimestamp(
        scene: Int,
        uin: UInt64,
        taskID: Int,
        currentSkewMs: Int64,
        using transport: any WeChatASRTransport
    ) async throws -> Int64 {
        let localBefore = Int64(Date().timeIntervalSince1970 * 1000)
        let request = try WeChatASRProtocol.buildTimestampRequest(
            scene: scene,
            uin: uin,
            taskID: taskID,
            timestampMs: localBefore + currentSkewMs
        )
        let (data, statusCode) = try await transport.performHTTP(request)
        guard statusCode == 200 else { throw serviceError }
        let fields = try WeChatProtobuf.decode(data)
        guard let serverMs = fields.last(where: { $0.number == 1 })?.varint else {
            throw PluginError.invalid("微信服务器校时响应无效。")
        }
        let localNow = Int64(Date().timeIntervalSince1970 * 1000)
        return Int64(serverMs) - localNow
    }

    private static func oauthHandshake(
        scene: Int,
        keyPair: WeChatSecp128r1.KeyPair,
        serverPublicKeyHex: String,
        deviceCode: String,
        uin: UInt64,
        renew: Bool,
        timestampMs: Int64,
        using transport: any WeChatASRTransport
    ) async throws -> (serverPublicKeyHex: String, genToken: String) {
        let request = try WeChatASRProtocol.buildOAuthRequest(
            scene: scene,
            publicKeyHex: keyPair.publicKeyHex,
            serverPublicKeyHex: serverPublicKeyHex,
            deviceCode: deviceCode,
            uin: uin,
            renew: renew,
            timestampMs: timestampMs
        )
        let (data, statusCode) = try await transport.performHTTP(request)
        guard statusCode == 200 else { throw serviceError }
        return try WeChatASRProtocol.parseOAuthResponse(data)
    }

    private static func genUin(
        scene: Int,
        deviceCode: String,
        serverPublicKeyHex: String,
        genToken: String,
        aesKey: String,
        timestampMs: Int64,
        using transport: any WeChatASRTransport
    ) async throws -> UInt64 {
        let request = try WeChatASRProtocol.buildGenUinRequest(
            scene: scene,
            deviceCode: deviceCode,
            serverPublicKeyHex: serverPublicKeyHex,
            genToken: genToken,
            aesKey: aesKey,
            timestampMs: timestampMs
        )
        let (data, statusCode) = try await transport.performHTTP(request)
        guard statusCode == 200 else { throw serviceError }
        return try WeChatASRProtocol.parseGenUinResponse(data, aesKey: aesKey)
    }
}

@MainActor protocol WeChatStandbyControlling: AnyObject {
    var status: WeChatStandbyStatus { get }
    var onStatusChange: ((WeChatStandbyStatus) -> Void)? { get set }
    func update(enabled: Bool)
    func teardown(clearCredentials: Bool)
}

@MainActor final class NoopWeChatStandbyController: WeChatStandbyControlling {
    var status: WeChatStandbyStatus = .off
    var onStatusChange: ((WeChatStandbyStatus) -> Void)?
    func update(enabled: Bool) {}
    func teardown(clearCredentials: Bool) {}
}

/// Main-actor bridge that binds macOS sleep/wake notifications and `NWPathMonitor` to `WeChatASRStandbyPool`.
/// Registers zero observers or monitors while fast-wake is disabled.
@MainActor final class WeChatASRStandbyCoordinator: WeChatStandbyControlling {
    static let shared = WeChatASRStandbyCoordinator(pool: .shared, usesSystemMonitors: true)

    let pool: WeChatASRStandbyPool
    private let usesSystemMonitors: Bool
    private var isEnabled = false
    private(set) var status: WeChatStandbyStatus = .off
    var onStatusChange: ((WeChatStandbyStatus) -> Void)?

    private var statusObserverID: UUID?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastInterfaceSignature: String?

    init(pool: WeChatASRStandbyPool, usesSystemMonitors: Bool = false) {
        self.pool = pool
        self.usesSystemMonitors = usesSystemMonitors
    }

    isolated deinit {
        stopSystemMonitors()
        let observerID = statusObserverID
        statusObserverID = nil
        let pool = self.pool
        Task {
            if let observerID { await pool.removeStatusObserver(observerID) }
            await pool.teardown(clearCredentials: true, disableFastWake: true)
        }
    }

    func update(enabled: Bool) {
        if enabled {
            isEnabled = true
            startObservingPoolStatusIfNeeded()
            startSystemMonitorsIfNeeded()
            let pool = self.pool
            Task { await pool.setFastWakeEnabled(true) }
        } else {
            guard isEnabled || status != .off || sleepObserver != nil || pathMonitor != nil else { return }
            isEnabled = false
            stopSystemMonitors()
            stopObservingPoolStatus()
            applyStatus(.off)
            let pool = self.pool
            Task { await pool.setFastWakeEnabled(false) }
        }
    }

    func teardown(clearCredentials: Bool) {
        isEnabled = false
        stopSystemMonitors()
        stopObservingPoolStatus()
        applyStatus(.off)
        let pool = self.pool
        Task { await pool.teardown(clearCredentials: clearCredentials, disableFastWake: true) }
    }

    func teardownAndWait(clearCredentials: Bool) async {
        isEnabled = false
        stopSystemMonitors()
        stopObservingPoolStatus()
        applyStatus(.off)
        await pool.teardown(clearCredentials: clearCredentials, disableFastWake: true)
    }

    private func startObservingPoolStatusIfNeeded() {
        guard statusObserverID == nil else { return }
        let pool = self.pool
        Task { [weak self] in
            let id = await pool.addStatusObserver { [weak self] next in
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    self.applyStatus(next)
                }
            }
            await MainActor.run { [weak self] in
                guard let self else {
                    Task { await pool.removeStatusObserver(id) }
                    return
                }
                if self.isEnabled, self.statusObserverID == nil {
                    self.statusObserverID = id
                } else {
                    Task { await pool.removeStatusObserver(id) }
                }
            }
        }
    }

    private func stopObservingPoolStatus() {
        guard let id = statusObserverID else { return }
        statusObserverID = nil
        let pool = self.pool
        Task { await pool.removeStatusObserver(id) }
    }

    private func startSystemMonitorsIfNeeded() {
        guard usesSystemMonitors else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if sleepObserver == nil {
            sleepObserver = workspaceCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    await self.pool.setSystemSleeping(true)
                }
            }
        }
        if wakeObserver == nil {
            wakeObserver = workspaceCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    await self.pool.setSystemSleeping(false)
                }
            }
        }
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "com.untitled.speech.wechat-path-monitor", qos: .utility)
            monitor.pathUpdateHandler = { [weak self] path in
                let available = path.status == .satisfied
                let signature = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    let changed = self.lastInterfaceSignature != nil && self.lastInterfaceSignature != signature
                    self.lastInterfaceSignature = signature
                    await self.pool.setNetworkAvailable(available, pathChanged: changed)
                }
            }
            pathMonitor = monitor
            monitor.start(queue: queue)
        }
    }

    private func stopSystemMonitors() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let sleepObserver {
            workspaceCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            workspaceCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let pathMonitor {
            pathMonitor.pathUpdateHandler = nil
            pathMonitor.cancel()
            self.pathMonitor = nil
        }
        lastInterfaceSignature = nil
    }

    private func applyStatus(_ next: WeChatStandbyStatus) {
        guard status != next else { return }
        status = next
        onStatusChange?(next)
    }
}
