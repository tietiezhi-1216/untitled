import Foundation
import UntitledPluginSDK

private final class WeChatStrictDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Runs Opus encoding, encryption, Snappy compression, handshake, and HTTP/WS I/O
/// completely off the main actor so HUD animations stay responsive.
private actor WeChatASRWorker {
    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var wsReader: Task<Void, Never>?
    private var uploader: Task<Void, Never>?
    private var encoder: WeChatOpusEncoder?

    private var credentials: WeChatBootstrapCredentials?
    private var voiceID = ""
    private var state = WeChatTranscriptState()

    private var pendingFrames: [Data] = []
    private var pendingBytes = 0
    private var inputEnded = false
    private var uploadWaiter: CheckedContinuation<Void, Never>?

    private var sequence: UInt64 = 0
    private var totalBytesSent: UInt64 = 0
    private var finishing = false
    private var closed = false
    private var failureReason: Error?
    private var stateWaiter: CheckedContinuation<Void, Never>?

    private var onTranscript: (@Sendable (String) -> Void)?
    private var onFailure: (@Sendable (Error) -> Void)?

    func start(
        cachedCredentials: WeChatBootstrapCredentials?,
        onTranscript: @escaping @Sendable (String) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws -> Bool {
        guard urlSession == nil, !closed else { throw CancellationError() }
        self.onTranscript = onTranscript
        self.onFailure = onFailure

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = TimeInterval(DoubaoASRLimits.maximumSeconds + 30)
        let session = URLSession(configuration: configuration, delegate: WeChatStrictDelegate(), delegateQueue: nil)
        self.urlSession = session

        do {
            let encoder = try WeChatOpusEncoder()
            self.encoder = encoder

            var activeCredentials: WeChatBootstrapCredentials
            var usedCached = false
            if let cachedCredentials {
                activeCredentials = cachedCredentials
                usedCached = true
            } else {
                activeCredentials = try await Self.bootstrap(using: session)
            }

            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }

            var activeSocket: URLSessionWebSocketTask
            var invalidatesCache = false
            do {
                activeSocket = try await Self.openNotifySocket(credentials: activeCredentials, using: session)
            } catch {
                guard usedCached, !closed, !Task.isCancelled else { throw error }
                invalidatesCache = true
                activeCredentials = try await Self.bootstrap(using: session)
                try Task.checkCancellation()
                guard !closed else { throw CancellationError() }
                activeSocket = try await Self.openNotifySocket(credentials: activeCredentials, using: session)
            }

            try Task.checkCancellation()
            guard !closed else {
                activeSocket.cancel(with: .normalClosure, reason: nil)
                throw CancellationError()
            }

            self.credentials = activeCredentials
            self.socket = activeSocket
            self.voiceID = activeCredentials.newVoiceID()
            self.state = WeChatTranscriptState()
            self.pendingFrames = []
            self.pendingBytes = 0
            self.inputEnded = false
            self.sequence = 0
            self.totalBytesSent = 0
            self.finishing = false
            self.failureReason = nil

            startWebSocketReader(socket: activeSocket)
            startUploader()
            return !invalidatesCache
        } catch {
            shutdown()
            throw Self.mapError(error)
        }
    }

    func enqueue(_ pcm: Data) throws {
        if let failureReason { throw failureReason }
        guard !closed, !finishing, let encoder, !pcm.isEmpty else {
            if closed || Task.isCancelled { throw CancellationError() }
            return
        }
        let encodedFrames = try encoder.encode(pcm)
        guard !encodedFrames.isEmpty else { return }

        let addedBytes = encodedFrames.reduce(0) { $0 + $1.count }
        guard pendingBytes + addedBytes <= DoubaoASRLimits.preconnectAudioBytes else {
            let overflow = PluginError.invalid("微信听写发送缓冲超过上限，请检查网络连接。")
            fail(overflow)
            throw overflow
        }
        pendingFrames.append(contentsOf: encodedFrames)
        pendingBytes += addedBytes
        wakeUploader()
    }

    func finish() async throws -> (text: String, credentials: WeChatBootstrapCredentials?) {
        if let failureReason { throw failureReason }
        guard !closed, !finishing, let encoder else {
            throw CancellationError()
        }
        finishing = true
        defer { wakeWaiter() }

        do {
            let tailFrames = try encoder.finish()
            if !tailFrames.isEmpty {
                pendingFrames.append(contentsOf: tailFrames)
                pendingBytes += tailFrames.reduce(0) { $0 + $1.count }
            }
            inputEnded = true
            wakeUploader()

            if let uploader {
                await uploader.value
            }
            if let failureReason { throw failureReason }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }

            if totalBytesSent == 0 {
                let text = try state.finalText(afterFinish: true, hadAudio: false)
                let saved = credentials
                shutdown()
                return (text, saved)
            }

            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(WeChatASRProtocol.finalTimeoutSeconds)
            var nextPoll = clock.now + .milliseconds(state.packetIntervalMs)

            while !closed && !Task.isCancelled {
                if let failureReason { throw failureReason }
                if state.isTerminal {
                    let final = try state.finalText(afterFinish: true, hadAudio: true)
                    let saved = credentials
                    shutdown()
                    return (final, saved)
                }
                let now = clock.now
                if now >= deadline {
                    throw PluginError.invalid("微信未确认定稿。已收到的草稿保留在面板中。")
                }
                if now >= nextPoll {
                    try await sendEndPoll()
                    nextPoll = clock.now + .milliseconds(state.packetIntervalMs)
                    continue
                }
                try await waitForStateChange(until: min(nextPoll, deadline))
            }
            throw failureReason ?? CancellationError()
        } catch {
            shutdown()
            throw Self.mapError(error)
        }
    }

    func cancel() {
        shutdown()
    }

    // MARK: - Upload Loop

    private func startUploader() {
        uploader = Task { [weak self] in
            guard let self else { return }
            await self.runUploadLoop()
        }
    }

    private func runUploadLoop() async {
        let clock = ContinuousClock()
        var packetBuffer = WeChatOpusEncoder.streamHeader
        var hasAudioInPacket = false
        var hasSentPacket = false
        var nextAllowedSendAt: ContinuousClock.Instant?

        do {
            while !closed && !Task.isCancelled {
                drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)

                if hasAudioInPacket {
                    let limitReached = packetBuffer.count >= state.packetLimit
                    let flushingEnd = inputEnded && pendingFrames.isEmpty
                    let now = clock.now
                    let intervalElapsed = nextAllowedSendAt.map { now >= $0 } ?? false

                    if flushingEnd {
                        let payload = packetBuffer
                        packetBuffer = Data()
                        hasAudioInPacket = false
                        hasSentPacket = true
                        nextAllowedSendAt = clock.now + .milliseconds(state.packetIntervalMs)
                        try await flush(payload: payload, isEnd: true)
                        break
                    } else if !hasSentPacket || limitReached || intervalElapsed {
                        if hasSentPacket, let targetSendAt = nextAllowedSendAt, now < targetSendAt {
                            try await clock.sleep(for: targetSendAt - now)
                            try Task.checkCancellation()
                            guard !closed else { return }
                            drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)
                        }
                        let sendAsEnd = inputEnded && pendingFrames.isEmpty
                        let payload = packetBuffer
                        packetBuffer = Data()
                        hasAudioInPacket = false
                        hasSentPacket = true
                        // Measure next packet interval from request start rather than response end
                        // so HTTPS RTT does not stack onto every chunk interval.
                        let sendStartedAt = clock.now
                        try await flush(payload: payload, isEnd: sendAsEnd)
                        nextAllowedSendAt = sendStartedAt + .milliseconds(state.packetIntervalMs)
                        if sendAsEnd { break }
                    } else {
                        try await waitUploadWake(until: nextAllowedSendAt)
                    }
                } else if inputEnded && pendingFrames.isEmpty {
                    if totalBytesSent > 0 {
                        try await flush(payload: Data(), isEnd: true)
                    }
                    break
                } else {
                    try await waitUploadWake(until: nil)
                }
            }
        } catch {
            guard !Task.isCancelled, !closed else { return }
            fail(Self.mapError(error))
        }
    }

    private func drainPendingFrames(into packetBuffer: inout Data, hasAudioInPacket: inout Bool) {
        var index = 0
        while index < pendingFrames.count {
            let frame = pendingFrames[index]
            if hasAudioInPacket && packetBuffer.count + frame.count > state.packetLimit {
                break
            }
            packetBuffer.append(frame)
            pendingBytes = max(0, pendingBytes - frame.count)
            hasAudioInPacket = true
            index += 1
        }
        if index > 0 {
            pendingFrames.removeFirst(index)
        }
    }

    private func flush(payload: Data, isEnd: Bool) async throws {
        sequence += 1
        let packetSeq = sequence
        totalBytesSent += UInt64(payload.count)
        if isEnd {
            state.markEndSent(sequence: packetSeq)
        }
        try await postAudioPacket(chunk: payload, sequence: packetSeq, isEnd: isEnd)
    }

    private func sendEndPoll() async throws {
        if state.endSequence == nil {
            state.markEndSent(sequence: sequence)
        }
        try await postAudioPacket(chunk: Data(), sequence: 0, isEnd: true)
    }

    private func waitUploadWake(until deadline: ContinuousClock.Instant?) async throws {
        if closed || Task.isCancelled { throw CancellationError() }
        if !pendingFrames.isEmpty || inputEnded { return }

        var timer: Task<Void, Never>?
        if let deadline {
            timer = Task { [weak self] in
                do {
                    try await ContinuousClock().sleep(until: deadline)
                    guard !Task.isCancelled else { return }
                    await self?.wakeUploader()
                } catch {
                    return
                }
            }
        }
        defer { timer?.cancel() }

        await withCheckedContinuation { continuation in
            guard !closed, pendingFrames.isEmpty, !inputEnded else {
                continuation.resume()
                return
            }
            uploadWaiter?.resume()
            uploadWaiter = continuation
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }

    private func wakeUploader() {
        let waiter = uploadWaiter
        uploadWaiter = nil
        waiter?.resume()
    }

    // MARK: - HTTP & WebSocket I/O

    private func postAudioPacket(chunk: Data, sequence: UInt64, isEnd: Bool) async throws {
        guard !closed, var activeCredentials = credentials, let urlSession else {
            throw CancellationError()
        }
        let taskID = activeCredentials.nextTaskID()
        credentials = activeCredentials

        let request = try WeChatASRProtocol.buildRecognizeHTTPRequest(
            credentials: activeCredentials,
            voiceID: voiceID,
            chunk: chunk,
            sequence: sequence,
            isEnd: isEnd,
            totalBytes: totalBytesSent,
            taskID: taskID
        )
        let (data, response) = try await urlSession.data(for: request)
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Self.serviceError
        }
        guard !data.isEmpty else { return }
        let plain = try WeChatAES.decrypt(data, key: activeCredentials.scene2AESKey)
        if let parsed = try WeChatASRProtocol.parseRecognizeResponse(plain) {
            try accept(parsed)
        }
    }

    private func startWebSocketReader(socket: URLSessionWebSocketTask) {
        wsReader = Task { [weak self, socket] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    try Task.checkCancellation()
                    guard let self else { return }
                    try await self.handleWebSocketMessage(message)
                    if await self.isClosed() { return }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.handleWebSocketError(error)
            }
        }
    }

    private func handleWebSocketMessage(_ message: URLSessionWebSocketTask.Message) throws {
        guard !closed else { return }
        if case .data(let frameData) = message, let activeCredentials = credentials {
            let keys = [activeCredentials.scene2AESKey, activeCredentials.scene1AESKey]
            if let parsed = try WeChatASRProtocol.parseNotifyPush(frameData, aesKeys: keys) {
                try accept(parsed)
            }
        }
    }

    private func handleWebSocketError(_ error: Error) {
        guard !closed, !finishing else { return }
        fail(Self.mapError(error))
    }

    private func isClosed() -> Bool {
        closed
    }

    private func accept(_ response: WeChatRecognizeResponse) throws {
        let changed = try state.accept(response, voiceID: voiceID)
        if changed, !state.currentText.isEmpty {
            onTranscript?(state.currentText)
        }
        if state.isTerminal || changed {
            wakeWaiter()
        }
    }

    private func waitForStateChange(until deadline: ContinuousClock.Instant) async throws {
        if state.isTerminal || closed || failureReason != nil { return }
        let timer = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
                guard !Task.isCancelled else { return }
                await self?.wakeWaiter()
            } catch {
                return
            }
        }
        defer { timer.cancel() }
        await withCheckedContinuation { continuation in
            guard !closed, !state.isTerminal, failureReason == nil else {
                continuation.resume()
                return
            }
            stateWaiter?.resume()
            stateWaiter = continuation
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }

    private func wakeWaiter() {
        let waiter = stateWaiter
        stateWaiter = nil
        waiter?.resume()
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        failureReason = error
        let callback = onFailure
        shutdown()
        callback?(error)
    }

    private func shutdown() {
        guard !closed else { return }
        closed = true
        wsReader?.cancel()
        wsReader = nil
        uploader?.cancel()
        uploader = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        encoder?.close()
        encoder = nil
        pendingFrames.removeAll(keepingCapacity: false)
        pendingBytes = 0
        credentials = nil
        onTranscript = nil
        onFailure = nil
        wakeUploader()
        wakeWaiter()
    }

    // MARK: - Anonymous Handshake & Notify Channel

    private static func bootstrap(using session: URLSession) async throws -> WeChatBootstrapCredentials {
        var lastError: Error = serviceError
        for _ in 0..<2 {
            try Task.checkCancellation()
            do {
                let deviceCode = try WeChatSigning.generateEphemeralDeviceCode()
                var clockSkewMs: Int64 = 0
                clockSkewMs = try await syncTimestamp(scene: 1, uin: 0, taskID: 1, currentSkewMs: clockSkewMs, using: session)

                let pair1 = try WeChatSecp128r1.generateKeyPair()
                let oauth1 = try await oauthHandshake(
                    scene: 1,
                    keyPair: pair1,
                    serverPublicKeyHex: "",
                    deviceCode: deviceCode,
                    uin: 0,
                    renew: false,
                    timestampMs: nowMs(skewMs: clockSkewMs),
                    using: session
                )
                let scene1AES = try WeChatSecp128r1.sharedAESKey(
                    privateKey: pair1.privateKey,
                    serverPublicKeyHex: oauth1.serverPublicKeyHex
                )
                let uin = try await genUin(
                    scene: 1,
                    deviceCode: deviceCode,
                    serverPublicKeyHex: oauth1.serverPublicKeyHex,
                    genToken: oauth1.genToken,
                    aesKey: scene1AES,
                    timestampMs: nowMs(skewMs: clockSkewMs),
                    using: session
                )

                let pair2 = try WeChatSecp128r1.generateKeyPair()
                let oauth2 = try await oauthHandshake(
                    scene: 2,
                    keyPair: pair2,
                    serverPublicKeyHex: "",
                    deviceCode: deviceCode,
                    uin: uin,
                    renew: false,
                    timestampMs: nowMs(skewMs: clockSkewMs),
                    using: session
                )
                var scene2AES = try WeChatSecp128r1.sharedAESKey(
                    privateKey: pair2.privateKey,
                    serverPublicKeyHex: oauth2.serverPublicKeyHex
                )

                if let refreshedSkew = try? await syncTimestamp(
                    scene: 2,
                    uin: uin,
                    taskID: 3,
                    currentSkewMs: clockSkewMs,
                    using: session
                ) {
                    clockSkewMs = refreshedSkew
                }

                if let renew2 = try? await oauthHandshake(
                    scene: 2,
                    keyPair: pair2,
                    serverPublicKeyHex: oauth2.serverPublicKeyHex,
                    deviceCode: deviceCode,
                    uin: uin,
                    renew: true,
                    timestampMs: nowMs(skewMs: clockSkewMs),
                    using: session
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
                    clockSkewMs: clockSkewMs
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func nowMs(skewMs: Int64) -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000) + skewMs
    }

    private static func syncTimestamp(
        scene: Int,
        uin: UInt64,
        taskID: Int,
        currentSkewMs: Int64,
        using session: URLSession
    ) async throws -> Int64 {
        let localBefore = Int64(Date().timeIntervalSince1970 * 1000)
        let request = try WeChatASRProtocol.buildTimestampRequest(
            scene: scene,
            uin: uin,
            taskID: taskID,
            timestampMs: localBefore + currentSkewMs
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw serviceError
        }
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
        using session: URLSession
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
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw serviceError
        }
        return try WeChatASRProtocol.parseOAuthResponse(data)
    }

    private static func genUin(
        scene: Int,
        deviceCode: String,
        serverPublicKeyHex: String,
        genToken: String,
        aesKey: String,
        timestampMs: Int64,
        using session: URLSession
    ) async throws -> UInt64 {
        let request = try WeChatASRProtocol.buildGenUinRequest(
            scene: scene,
            deviceCode: deviceCode,
            serverPublicKeyHex: serverPublicKeyHex,
            genToken: genToken,
            aesKey: aesKey,
            timestampMs: timestampMs
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw serviceError
        }
        return try WeChatASRProtocol.parseGenUinResponse(data, aesKey: aesKey)
    }

    private static func openNotifySocket(
        credentials: WeChatBootstrapCredentials,
        using session: URLSession
    ) async throws -> URLSessionWebSocketTask {
        var wsRequest = URLRequest(url: URL(string: WeChatASRProtocol.wsURL)!, timeoutInterval: 8)
        wsRequest.setValue(WeChatASRProtocol.wsSubprotocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        wsRequest.setValue(WeChatASRProtocol.wsUserAgent, forHTTPHeaderField: "User-Agent")
        let socket = session.webSocketTask(with: wsRequest)
        socket.maximumMessageSize = DoubaoASRLimits.messageBytes
        socket.resume()

        let openFrame = try WeChatASRProtocol.buildOpenNotifyWSFrame(credentials: credentials)
        let timeoutTask = Task {
            do {
                try await ContinuousClock().sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                socket.cancel(with: .goingAway, reason: nil)
            } catch {
                return
            }
        }
        defer { timeoutTask.cancel() }

        do {
            try await socket.send(.data(openFrame))
            let ackMessage = try await socket.receive()
            guard case .data(let ackData) = ackMessage,
                  let status = try WeChatASRProtocol.parseWSAckStatus(ackData),
                  status == 200 else {
                socket.cancel(with: .normalClosure, reason: nil)
                throw serviceError
            }
            return socket
        } catch {
            socket.cancel(with: .normalClosure, reason: nil)
            throw error
        }
    }

    private static var serviceError: PluginError {
        .invalid("微信语音服务暂时不可用，请检查网络后重试，或在语音输入设置中切换为豆包。")
    }

    private static func mapError(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled {
            return CancellationError()
        }
        if let pluginError = error as? PluginError {
            return pluginError
        }
        return serviceError
    }
}

/// Main-actor facade for WeChat dictation; all encoding, crypto, and network work runs in `WeChatASRWorker`.
@MainActor final class WeChatASRClient: DictationSpeechSession {
    var onTranscript: ((String) -> Void)?
    var onFailure: ((Error) -> Void)?

    private let sessionCache: WeChatASRSessionCache
    private let worker = WeChatASRWorker()
    private var started = false
    private var closed = false
    private var failureReason: Error?

    init(sessionCache: WeChatASRSessionCache = .shared) {
        self.sessionCache = sessionCache
    }

    isolated deinit {
        cancel()
    }

    func start() async throws {
        guard !started, !closed else { throw CancellationError() }
        started = true
        let cached = sessionCache.takeIfValid()
        do {
            let keptCache = try await worker.start(
                cachedCredentials: cached,
                onTranscript: { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed else { return }
                        self.onTranscript?(text)
                    }
                },
                onFailure: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed else { return }
                        self.failureReason = error
                        let callback = self.onFailure
                        self.sessionCache.clear()
                        self.cleanupCallbacksAndState()
                        callback?(error)
                    }
                }
            )
            if !keptCache {
                sessionCache.clear()
            }
            if closed {
                let activeWorker = worker
                await activeWorker.cancel()
                throw CancellationError()
            }
        } catch {
            sessionCache.clear()
            cleanupCallbacksAndState()
            throw error
        }
    }

    func send(_ pcm: Data) async throws {
        if let failureReason { throw failureReason }
        guard !closed else { throw CancellationError() }
        do {
            try await worker.enqueue(pcm)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            failureReason = error
            sessionCache.clear()
            cleanupCallbacksAndState()
            throw error
        }
    }

    func finish() async throws -> String {
        if let failureReason { throw failureReason }
        guard !closed else { throw CancellationError() }
        do {
            let result = try await worker.finish()
            if let credentials = result.credentials, !closed {
                sessionCache.store(credentials)
            }
            cleanupCallbacksAndState()
            return result.text
        } catch {
            sessionCache.clear()
            cleanupCallbacksAndState()
            throw error
        }
    }

    func cancel() {
        guard !closed else { return }
        cleanupCallbacksAndState()
        let activeWorker = worker
        Task { await activeWorker.cancel() }
    }

    private func cleanupCallbacksAndState() {
        closed = true
        onTranscript = nil
        onFailure = nil
    }
}
