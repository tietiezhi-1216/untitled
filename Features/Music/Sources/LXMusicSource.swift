import CFNetwork
import CryptoKit
import Darwin
import Foundation
import os
import Security

struct LXSourceMetadata: Codable, Equatable, Sendable {
    var name: String = ""
    var version: String = ""
    var author: String = ""
    var description: String = ""
    var homepage: String = ""
}

struct LXSourceCapabilities: Codable, Equatable, Sendable {
    let platforms: [String: [String]]
    var meta: LXSourceMetadata = .init()
}

enum LXMusicSource {
    fileprivate static let helperIdentifier = "com.untitled.app.lx-music-source"
    fileprivate static let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/UntitledLXMusicSource")
    private static let active = OSAllocatedUnfairLock(initialState: 0)
    fileprivate static let scriptLimit = 2 * 1024 * 1024
    fileprivate static let infoLimit = 32 * 1024
    fileprivate static let frameLimit = 512 * 1024
    fileprivate static let platformsAllowed: Set<String> = ["kw", "kg", "tx", "wy", "mg"]
    fileprivate static let qualitiesAllowed: Set<String> = ["128k", "320k", "flac", "flac24bit"]

    static func inspect(_ script: Data) async throws -> LXSourceCapabilities {
        try await inspect(script, helperURL: helper)
    }

    static func resolve(_ script: Data, platform: String, musicInfo: Data, quality: String) async throws -> URL {
        try await resolve(script, platform: platform, musicInfo: musicInfo, quality: quality, helperURL: helper)
    }

    static func inspect(_ script: Data, helperURL: URL, deadline: Duration = .seconds(30)) async throws -> LXSourceCapabilities {
        let reply = try await run(.init(operation: .inspect, script: scriptText(script)), helperURL: helperURL, deadline: deadline)
        return try validateCapabilities(reply)
    }

    static func resolve(_ script: Data, platform: String, musicInfo: Data, quality: String,
                        helperURL: URL, deadline: Duration = .seconds(15)) async throws -> URL {
        guard platformsAllowed.contains(platform), qualitiesAllowed.contains(quality) else { throw Failure.unsupported }
        let info = try validatedMusicInfo(musicInfo)
        let operation = Payload(operation: .resolve, script: try scriptText(script), platform: platform,
                                quality: quality, musicInfo: info)
        let reply = try await run(operation, helperURL: helperURL, deadline: deadline)
        return try await validatedPlayURL(reply.url)
    }

    static func probePlayable(_ url: URL, timeout: TimeInterval = 3.5) async -> URL? {
        guard let initial = LXPublicHTTPS(url.absoluteString) else { return nil }
        return await LXAudioProbe.verify(initial, timeout: timeout)
    }

    fileprivate static func validateCapabilities(_ reply: Reply) throws -> LXSourceCapabilities {
        guard reply.kind == .capabilities, let platforms = reply.platforms,
              !platforms.isEmpty, platforms.keys.allSatisfy({ platformsAllowed.contains($0) }),
              platforms.values.allSatisfy({ !$0.isEmpty && Set($0).count == $0.count && qualitiesAllowed.isSuperset(of: $0) }) else {
            throw Failure.noPlayback
        }
        return .init(platforms: platforms, meta: reply.meta ?? .init())
    }

    fileprivate static func validatedMusicInfo(_ data: Data) throws -> String {
        guard data.count <= infoLimit, let info = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw Failure.musicInfo }
        return info
    }

    fileprivate static func validatedPlayURL(_ text: String?) async throws -> URL {
        guard let text, let destination = LXPublicHTTPS(text) else { throw Failure.badURL }
        let route = (try? LXHTTPSRoute.current(for: destination.url)) ?? .direct
        if case .direct = route {
            _ = try await destination.publicAddress()
        }
        return destination.url
    }

    fileprivate static func scriptText(_ data: Data) throws -> String {
        guard !data.isEmpty, data.count <= scriptLimit, let script = String(data: data, encoding: .utf8) else {
            throw Failure.scriptFile
        }
        return script
    }

    fileprivate static func validateHelper(_ url: URL) throws {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any], fields[kSecCodeInfoIdentifier as String] as? String == helperIdentifier,
              let entitlements = fields[kSecCodeInfoEntitlementsDict as String] as? [String: Bool],
              entitlements == ["com.apple.security.app-sandbox": true] else { throw Failure.helper }
    }

    private static func run(_ payload: Payload, helperURL: URL, deadline: Duration) async throws -> Reply {
        try Task.checkCancellation()
        let acquired = active.withLock { count in
            guard count < 2 else { return false }
            count += 1
            return true
        }
        guard acquired else { throw Failure.busy }
        defer { active.withLock { $0 -= 1 } }
        try validateHelper(helperURL)
        let child = try LXProcess(helperURL)
        return try await child.bounded(by: deadline) {
            try await child.send(payload)
            return try await listenOneShot(to: child)
        }
    }

    private static func listenOneShot(to child: LXProcess) async throws -> Reply {
        var requests: [Int: Task<Void, Never>] = [:]
        let outcome: Result<Reply, any Error>
        do {
            outcome = .success(try await readOneShot(from: child, requests: &requests))
        } catch { outcome = .failure(error) }
        child.stop()
        for request in requests.values { request.cancel() }
        for request in requests.values { await request.value }
        return try outcome.get()
    }

    private static func readOneShot(from child: LXProcess, requests: inout [Int: Task<Void, Never>]) async throws -> Reply {
        for _ in 0..<256 {
            try Task.checkCancellation()
            let line = try await child.readLine(limit: frameLimit)
            guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { throw Failure.helper }
            switch reply.kind {
            case .capabilities, .url: return reply
            case .error, .resolveError: throw reply.code ?? Failure.script
            case .cancel:
                if let id = reply.id { requests[id]?.cancel(); requests.removeValue(forKey: id) }
            case .request:
                guard let id = reply.id, id > 0, requests[id] == nil, requests.count < 16,
                      let request = reply.request else { throw Failure.request }
                requests[id] = Task {
                    let response = (try? await LXHTTP.send(request, id: id)) ?? LXHTTPResponse(id: id, error: true)
                    if !Task.isCancelled { try? await child.send(response) }
                }
            }
        }
        throw Failure.request
    }

    fileprivate struct Payload: Encodable, Sendable {
        enum Operation: String, Encodable { case inspect, resolve, session }
        let operation: Operation
        let script: String
        var platform: String? = nil
        var quality: String? = nil
        var musicInfo: String? = nil
    }

    fileprivate struct ResolveCommand: Encodable, Sendable {
        let kind = "resolve"
        let resolveID: Int
        let platform: String
        let quality: String
        let musicInfo: String
    }

    fileprivate struct ShutdownCommand: Encodable, Sendable {
        let kind = "shutdown"
    }

    fileprivate struct Reply: Decodable, Sendable {
        enum Kind: String, Decodable { case capabilities, url, error, resolveError, request, cancel }
        let kind: Kind
        let platforms: [String: [String]]?
        let meta: LXSourceMetadata?
        let url: String?
        let code: Failure?
        let id: Int?
        let resolveID: Int?
        let request: LXHTTPRequest?
    }

    enum Failure: String, Decodable, LocalizedError {
        case helper, scriptFile, script, musicInfo, noPlayback, unsupported, playback, badURL, deadline, busy, request

        var errorDescription: String? {
            switch self {
            case .helper: "无法启动隔离的 LX 音源助手，请重新安装 Untitled。"
            case .scriptFile: "请选择不超过 2 MiB 的 UTF-8 LX JavaScript 文件。"
            case .script: "LX 音源脚本执行失败，请检查脚本。"
            case .musicInfo: "这首歌曲的 LX 播放信息无效。"
            case .noPlayback: "LX 音源脚本没有声明可用的在线播放平台和音质。"
            case .unsupported: "当前音源不支持这个平台或音质。"
            case .playback: "当前音源无法获取播放地址。"
            case .badURL: "LX 音源脚本返回了无效的播放地址。"
            case .deadline: "LX 音源脚本执行超时。"
            case .busy: "LX 音源正忙，请稍后再试。"
            case .request: "LX 音源的网络请求无效或超出限制。"
            }
        }
    }
}

/// Manages a single long-lived helper process for the active LX source script, matching LX Music Desktop's
/// initialize-once runtime model while keeping idle cleanup, strict timeouts, and full lifecycle teardown.
actor LXSourceRuntime {
    private static let idleTimeout: Duration = .seconds(300)
    private static let initTimeout: Duration = .seconds(25)
    private static let resolveTimeout: Duration = .seconds(9)

    private struct ActiveProcess {
        let sourceID: UUID
        let digest: Data
        let child: LXProcess
        let capabilities: LXSourceCapabilities
    }

    private let helperURL: URL
    private var active: ActiveProcess?
    private var currentSessionID: UUID?
    private var pendingInit: (sourceID: UUID, digest: Data, task: Task<LXSourceCapabilities, any Error>)?
    private var readerTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var httpTasks: [Int: Task<Void, Never>] = [:]
    private var nextResolveID = 0
    private var initWaiter: CheckedContinuation<LXSourceCapabilities, any Error>?
    private var resolveWaiters: [Int: CheckedContinuation<String, any Error>] = [:]
    private var cancelledResolves: Set<Int> = []

    init(helperURL: URL = LXMusicSource.helper) {
        self.helperURL = helperURL
    }

    func prepare(sourceID: UUID, script: Data) async throws -> LXSourceCapabilities {
        try Task.checkCancellation()
        cancelIdleTimer()
        let digest = Data(SHA256.hash(data: script))
        if let active, active.sourceID == sourceID, active.digest == digest, active.child.isRunning {
            scheduleIdleTimer()
            return active.capabilities
        }
        if let pendingInit, pendingInit.sourceID == sourceID, pendingInit.digest == digest {
            return try await pendingInit.task.value
        }
        pendingInit?.task.cancel()
        let task = Task { try await self.startSession(sourceID: sourceID, script: script, digest: digest) }
        pendingInit = (sourceID, digest, task)
        defer {
            if pendingInit?.sourceID == sourceID, pendingInit?.digest == digest {
                pendingInit = nil
            }
        }
        return try await task.value
    }

    func resolve(sourceID: UUID, script: Data, platform: String, quality: String, musicInfo: Data,
                 timeout: Duration = LXSourceRuntime.resolveTimeout) async throws -> URL {
        guard LXMusicSource.platformsAllowed.contains(platform),
              LXMusicSource.qualitiesAllowed.contains(quality) else { throw LXMusicSource.Failure.unsupported }
        let info = try LXMusicSource.validatedMusicInfo(musicInfo)
        _ = try await prepare(sourceID: sourceID, script: script)
        guard let session = active, session.child.isRunning else { throw LXMusicSource.Failure.helper }
        guard session.capabilities.platforms[platform]?.contains(quality) == true else {
            throw LXMusicSource.Failure.unsupported
        }

        cancelIdleTimer()
        nextResolveID += 1
        let rid = nextResolveID
        defer {
            cancelledResolves.remove(rid)
            if resolveWaiters.isEmpty { scheduleIdleTimer() }
        }
        let command = LXMusicSource.ResolveCommand(resolveID: rid, platform: platform, quality: quality, musicInfo: info)

        let rawURL: String = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await self.sendResolve(command, on: session.child)
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw LXMusicSource.Failure.deadline
                }
                defer { group.cancelAll() }
                do {
                    guard let value = try await group.next() else { throw LXMusicSource.Failure.playback }
                    return value
                } catch {
                    self.cancelResolveWaiter(rid, error: error)
                    if case LXMusicSource.Failure.deadline = error {
                        // Reset a wedged script process only if it stopped responding.
                        self.resetIfUnhealthy(sourceID: sourceID)
                    }
                    throw error
                }
            }
        } onCancel: {
            Task { await self.cancelResolveWaiter(rid, error: CancellationError()) }
        }

        return try await LXMusicSource.validatedPlayURL(rawURL)
    }

    func shutdown() async {
        pendingInit?.task.cancel()
        pendingInit = nil
        cancelIdleTimer()
        tearDown(error: CancellationError())
    }

    private func startSession(sourceID: UUID, script: Data, digest: Data) async throws -> LXSourceCapabilities {
        tearDown(error: CancellationError())
        let text = try LXMusicSource.scriptText(script)
        try LXMusicSource.validateHelper(helperURL)
        let child = try LXProcess(helperURL)
        let sessionID = UUID()
        currentSessionID = sessionID

        let readLoop = Task { [weak self] in
            guard let self else { return }
            await self.pump(child: child, sessionID: sessionID)
        }
        readerTask = readLoop

        let capabilities: LXSourceCapabilities
        do {
            capabilities = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: LXSourceCapabilities.self) { group in
                    group.addTask {
                        try await self.sendInit(script: text, on: child)
                    }
                    group.addTask {
                        try await Task.sleep(for: Self.initTimeout)
                        throw LXMusicSource.Failure.deadline
                    }
                    defer { group.cancelAll() }
                    guard let caps = try await group.next() else { throw LXMusicSource.Failure.helper }
                    return caps
                }
            } onCancel: {
                Task { await self.tearDownIfCurrent(sessionID, error: CancellationError()) }
            }
        } catch {
            tearDownIfCurrent(sessionID, error: error)
            child.stop()
            throw error
        }

        guard currentSessionID == sessionID else {
            child.stop()
            throw CancellationError()
        }
        active = ActiveProcess(sourceID: sourceID, digest: digest, child: child, capabilities: capabilities)
        scheduleIdleTimer()
        return capabilities
    }

    private func sendInit(script: String, on child: LXProcess) async throws -> LXSourceCapabilities {
        try await withCheckedThrowingContinuation { continuation in
            initWaiter = continuation
            Task {
                do {
                    try await child.send(LXMusicSource.Payload(operation: .session, script: script))
                } catch {
                    self.failInit(with: error)
                }
            }
        }
    }

    private func sendResolve(_ command: LXMusicSource.ResolveCommand, on child: LXProcess) async throws -> String {
        if cancelledResolves.remove(command.resolveID) != nil || Task.isCancelled {
            throw CancellationError()
        }
        return try await withCheckedThrowingContinuation { continuation in
            resolveWaiters[command.resolveID] = continuation
            Task {
                do {
                    try await child.send(command)
                } catch {
                    self.cancelResolveWaiter(command.resolveID, error: error)
                }
            }
        }
    }

    private func pump(child: LXProcess, sessionID: UUID) async {
        while !Task.isCancelled {
            do {
                let line = try await child.readLine(limit: LXMusicSource.frameLimit)
                guard currentSessionID == sessionID else { return }
                guard let reply = try? JSONDecoder().decode(LXMusicSource.Reply.self, from: line) else {
                    tearDownIfCurrent(sessionID, error: LXMusicSource.Failure.helper)
                    return
                }
                handleReply(reply, child: child, sessionID: sessionID)
            } catch {
                tearDownIfCurrent(sessionID, error: LXMusicSource.Failure.helper)
                return
            }
        }
    }

    private func handleReply(_ reply: LXMusicSource.Reply, child: LXProcess, sessionID: UUID) {
        guard currentSessionID == sessionID else { return }
        switch reply.kind {
        case .capabilities:
            do {
                let caps = try LXMusicSource.validateCapabilities(reply)
                if let waiter = initWaiter {
                    initWaiter = nil
                    waiter.resume(returning: caps)
                }
            } catch {
                failInit(with: error)
                tearDownIfCurrent(sessionID, error: error)
            }
        case .url:
            if let rid = reply.resolveID, let waiter = resolveWaiters.removeValue(forKey: rid) {
                if let url = reply.url {
                    waiter.resume(returning: url)
                } else {
                    waiter.resume(throwing: LXMusicSource.Failure.badURL)
                }
            }
        case .resolveError:
            if let rid = reply.resolveID, let waiter = resolveWaiters.removeValue(forKey: rid) {
                waiter.resume(throwing: reply.code ?? LXMusicSource.Failure.playback)
            }
        case .error:
            let err = reply.code ?? LXMusicSource.Failure.script
            failInit(with: err)
            tearDownIfCurrent(sessionID, error: err)
        case .cancel:
            if let id = reply.id {
                httpTasks.removeValue(forKey: id)?.cancel()
            }
        case .request:
            guard let id = reply.id, id > 0, httpTasks[id] == nil, httpTasks.count < 24,
                  let request = reply.request else {
                if let id = reply.id {
                    Task { try? await child.send(LXHTTPResponse(id: id, error: true)) }
                }
                return
            }
            httpTasks[id] = Task { [weak self] in
                let response = (try? await LXHTTP.send(request, id: id)) ?? LXHTTPResponse(id: id, error: true)
                if !Task.isCancelled {
                    try? await child.send(response)
                }
                guard let self else { return }
                await self.finishHTTP(id)
            }
        }
    }

    private func finishHTTP(_ id: Int) {
        httpTasks.removeValue(forKey: id)
    }

    private func failInit(with error: any Error) {
        if let waiter = initWaiter {
            initWaiter = nil
            waiter.resume(throwing: error)
        }
    }

    private func cancelResolveWaiter(_ rid: Int, error: any Error) {
        if let waiter = resolveWaiters.removeValue(forKey: rid) {
            waiter.resume(throwing: error)
        } else {
            cancelledResolves.insert(rid)
        }
    }

    private func resetIfUnhealthy(sourceID: UUID) {
        if active?.sourceID == sourceID, resolveWaiters.isEmpty {
            // Keep healthy process alive if only a single network resolve timed out, unless process died.
            if active?.child.isRunning != true {
                tearDown(error: LXMusicSource.Failure.helper)
            }
        }
    }

    private func scheduleIdleTimer() {
        cancelIdleTimer()
        guard active != nil else { return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTimeout)
            guard !Task.isCancelled, let self else { return }
            await self.shutdownIfIdle()
        }
    }

    private func cancelIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func shutdownIfIdle() {
        guard resolveWaiters.isEmpty, initWaiter == nil else { return }
        tearDown(error: CancellationError())
    }

    private func tearDownIfCurrent(_ sessionID: UUID, error: any Error) {
        guard currentSessionID == sessionID else { return }
        tearDown(error: error)
    }

    private func tearDown(error: any Error) {
        currentSessionID = nil
        cancelIdleTimer()
        readerTask?.cancel()
        readerTask = nil
        for task in httpTasks.values { task.cancel() }
        httpTasks.removeAll()
        if let waiter = initWaiter {
            initWaiter = nil
            waiter.resume(throwing: error)
        }
        let waiters = resolveWaiters
        resolveWaiters.removeAll()
        cancelledResolves.removeAll()
        for waiter in waiters.values {
            waiter.resume(throwing: error)
        }
        if let process = active?.child {
            active = nil
            process.stop()
        } else {
            active = nil
        }
    }
}

private struct LXHTTPRequest: Decodable, Sendable {
    let url: String
    let method: String
    let headers: [String: String]
    let body: String?
    let timeout: Int
}

private struct LXHTTPResponse: Encodable, Sendable {
    let kind = "response"
    let id: Int
    var error = false
    var statusCode: Int? = nil
    var headers: [String: String]? = nil
    var body: String? = nil
}

private struct LXPublicHTTPS {
    let url: URL
    let host: String

    init?(_ raw: String) {
        guard raw.utf8.count <= 8192, raw.utf8.allSatisfy({ $0 > 32 && $0 != 127 && $0 != 92 }),
              let parsed = URLComponents(string: raw),
              let scheme = parsed.scheme?.lowercased(), ["https", "http"].contains(scheme),
              parsed.user == nil, parsed.password == nil,
              let name = parsed.host?.lowercased(), let encodedName = parsed.percentEncodedHost?.lowercased(),
              encodedName == name, name.utf8.count <= 253, let url = parsed.url else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { return nil }
        if Self.addressBytes(name, family: AF_INET) != nil {
            guard Self.publicIP(name) else { return nil }
        } else {
            let deniedSuffixes = [".localhost", ".local", ".localdomain", ".internal", ".home", ".home.arpa",
                                  ".test", ".invalid", ".example", ".onion"]
            guard let last = labels.last, !last.allSatisfy(\.isNumber), !deniedSuffixes.contains(where: name.hasSuffix) else { return nil }
        }
        self.url = url
        self.host = name
    }

    func publicAddress() async throws -> String {
        if Self.publicIP(host) { return host }
        let resolver = try LXProcess(URL(fileURLWithPath: "/usr/bin/dscacheutil"), arguments: ["-q", "host", "-a", "name", host])
        let data = try await resolver.bounded(by: .seconds(3)) {
            try await resolver.closeInput()
            return try await resolver.readAll(limit: 8192)
        }
        let addresses = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[0] == "ip_address:" || parts[0] == "ipv6_address:" else { return nil }
            return String(parts[1])
        }
        guard let first = addresses.first, addresses.allSatisfy(Self.publicIP) else { throw LXMusicSource.Failure.badURL }
        return addresses.first(where: { Self.addressBytes($0, family: AF_INET) != nil }) ?? first
    }

    private static func addressBytes(_ address: String, family: Int32) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: family == AF_INET ? 4 : 16)
        return inet_pton(family, address, &bytes) == 1 ? bytes : nil
    }

    private static func publicIP(_ address: String) -> Bool {
        if let bytes = addressBytes(address, family: AF_INET) {
            let first = bytes[0], second = bytes[1], third = bytes[2]
            switch (first, second, third) {
            case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _), (100, 64...127, _),
                 (169, 254, _), (172, 16...31, _), (192, 168, _), (192, 0, 0), (192, 0, 2),
                 (192, 88, 99), (198, 18...19, _), (198, 51, 100), (203, 0, 113): return false
            default: return true
            }
        }
        guard let bytes = addressBytes(address, family: AF_INET6), (0x20...0x3f).contains(bytes[0]) else { return false }
        switch (bytes[0], bytes[1], bytes[2], bytes[3]) {
        case (0x20, 0x01, 0...1, _), (0x20, 0x01, 0x0d, 0xb8), (0x20, 0x02, _, _), (0x3f, 0xff, 0...15, _): return false
        default: return true
        }
    }
}

enum LXHTTPSRoute: Equatable {
    case direct, systemProxy(String, Int)

    fileprivate static func current(for url: URL) throws -> Self {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let rules = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              let route = select(rules, environment: ProcessInfo.processInfo.environment) else {
            throw LXMusicSource.Failure.request
        }
        return route
    }

    static func select(_ rules: [[String: Any]], environment: [String: String]) -> Self? {
        let environmentProxies = ["http_proxy", "https_proxy", "all_proxy"]
        guard !environment.contains(where: {
            environmentProxies.contains($0.key.lowercased()) && !$0.value.isEmpty
        }), !rules.isEmpty else { return nil }
        if rules.count == 1, rules[0][kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String { return .direct }
        let staticTypes = [kCFProxyTypeHTTP as String, kCFProxyTypeHTTPS as String, kCFProxyTypeSOCKS as String]
        guard rules.allSatisfy({ rule in
            guard let type = rule[kCFProxyTypeKey as String] as? String, staticTypes.contains(type),
                  let host = rule[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
                  let port = rule[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port) else { return false }
            return rule[kCFProxyUsernameKey as String] == nil && rule[kCFProxyPasswordKey as String] == nil
        }) else { return nil }
        guard let first = rules.first, let host = first[kCFProxyHostNameKey as String] as? String,
              let port = first[kCFProxyPortNumberKey as String] as? Int else { return nil }
        return .systemProxy(host, port)
    }

    static func proxyConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return configuration
    }
}

private final class LXProxySessionDelegate: NSObject, URLSessionTaskDelegate {
    private let allowPublicRedirects: Bool

    init(allowPublicRedirects: Bool = false) {
        self.allowPublicRedirects = allowPublicRedirects
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if allowPublicRedirects, let target = request.url, LXPublicHTTPS(target.absoluteString) != nil {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        respond(to: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        respond(to: challenge, completionHandler: completionHandler)
    }

    private func respond(to challenge: URLAuthenticationChallenge,
                         completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

private enum LXAudioProbe {
    private static let maxRedirects = 5
    private static let badContentPrefixes = ["text/html", "text/plain", "application/json", "application/xml", "text/xml"]

    static func verify(_ initial: LXPublicHTTPS, timeout: TimeInterval) async -> URL? {
        var current = initial
        for _ in 0...maxRedirects {
            try? Task.checkCancellation()
            if Task.isCancelled { return nil }
            let route = (try? LXHTTPSRoute.current(for: current.url)) ?? .direct
            let result = await singleProbe(current, route: route, timeout: timeout)
            switch result {
            case .playable(let url):
                return url
            case .redirect(let location):
                guard let resolved = URL(string: location, relativeTo: current.url)?.absoluteURL,
                      let next = LXPublicHTTPS(resolved.absoluteString) else { return nil }
                current = next
            case .failed:
                return nil
            }
        }
        return nil
    }

    private enum ProbeResult {
        case playable(URL), redirect(String), failed
    }

    private static func singleProbe(_ destination: LXPublicHTTPS, route: LXHTTPSRoute, timeout: TimeInterval) async -> ProbeResult {
        var request = URLRequest(url: destination.url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        request.setValue("Untitled", forHTTPHeaderField: "User-Agent")

        let ms = Int(max(1000, timeout * 1000))
        switch route {
        case .direct:
            guard let address = try? await destination.publicAddress() else { return .failed }
            return await curlProbe(request, address: address, timeout: ms, proxy: nil)
        case .systemProxy(let host, let port):
            if destination.url.scheme?.lowercased() == "http" {
                return await curlProbe(request, address: nil, timeout: ms, proxy: "\(host):\(port)")
            }
            return await sessionProbe(request, timeout: timeout)
        }
    }

    private static func sessionProbe(_ request: URLRequest, timeout: TimeInterval) async -> ProbeResult {
        let session = URLSession(configuration: LXHTTPSRoute.proxyConfiguration(timeout: timeout),
                                 delegate: LXProxySessionDelegate(allowPublicRedirects: false), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse else { return .failed }
        if (300...399).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"), !location.isEmpty {
            return .redirect(location)
        }
        guard [200, 206].contains(http.statusCode) else { return .failed }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if badContentPrefixes.contains(where: { contentType.hasPrefix($0) }) { return .failed }
        var sample = Data()
        do {
            for try await byte in bytes {
                sample.append(byte)
                if sample.count >= 32 { break }
            }
        } catch {
            if sample.count < 16 { return .failed }
        }
        guard !sample.isEmpty, !looksLikeTextError(sample), let finalURL = request.url else { return .failed }
        return .playable(finalURL)
    }

    private static func looksLikeTextError(_ data: Data) -> Bool {
        let prefix = String(decoding: data.prefix(32), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return prefix.hasPrefix("<!doctype") || prefix.hasPrefix("<html") || prefix.hasPrefix("<?xml")
            || prefix.hasPrefix("{\"") || prefix.hasPrefix("[{\"")
    }

    private static func curlProbe(_ request: URLRequest, address: String?, timeout: Int, proxy: String?) async -> ProbeResult {
        guard let url = request.url else { return .failed }
        let secure = url.scheme?.lowercased() != "http"
        let port = url.port ?? (secure ? 443 : 80)
        var config = ["silent", "globoff", "include", "proto = \"=http,https\"", "max-redirs = 0",
                      "max-time = \(Double(timeout) / 1000)", "range = \"0-1023\""]
        config.append(LXHTTP.option("url", url.absoluteString))
        if let proxy {
            config.append(LXHTTP.option("proxy", "http://\(proxy)"))
        } else if let address {
            let endpoint = address.contains(":") ? "[\(address)]" : address
            config.append(LXHTTP.option("connect-to", ":\(port):\(endpoint):\(port)"))
        }
        config.append(LXHTTP.option("header", "User-Agent: Untitled"))
        let input = Data((config.joined(separator: "\n") + "\n").utf8)
        guard let curl = try? LXProcess(URL(fileURLWithPath: "/usr/bin/curl"), arguments: ["--disable", "--config", "-"]) else {
            return .failed
        }
        guard let raw = try? await curl.bounded(by: .milliseconds(timeout + 300), {
            try await curl.write(input)
            try await curl.closeInput()
            return try await curl.readAll(limit: 64 * 1024)
        }) else { return .failed }
        // Accept curl exit 0 or 23 (write error if server sent > range) / 18 as long as headers & bytes arrived.
        guard let parsed = try? LXHTTP.parseRawResponse(raw) else { return .failed }
        if (300...399).contains(parsed.status), let location = parsed.headers["location"], !location.isEmpty {
            return .redirect(location)
        }
        guard [200, 206].contains(parsed.status), !parsed.body.isEmpty, !looksLikeTextError(parsed.body) else { return .failed }
        let contentType = (parsed.headers["content-type"] ?? "").lowercased()
        if badContentPrefixes.contains(where: { contentType.hasPrefix($0) }) { return .failed }
        return .playable(url)
    }
}

private enum LXHTTP {
    private static let bodyLimit = 512 * 1024
    private static let headerLimit = 24 * 1024
    private static let maxRedirects = 5
    private static let blockedHeaders: Set<String> = ["host", "content-length", "connection", "proxy-authorization",
                                                      "proxy-connection", "transfer-encoding"]

    static func send(_ request: LXHTTPRequest, id: Int) async throws -> LXHTTPResponse {
        let initialMethod = request.method.uppercased()
        guard ["GET", "HEAD", "POST"].contains(initialMethod),
              request.headers.count <= 24, (100...30000).contains(request.timeout),
              let initialDest = LXPublicHTTPS(request.url) else { throw LXMusicSource.Failure.request }
        let timeout = Double(request.timeout) / 1000
        var validatedHeaders: [(String, String)] = []
        for (key, value) in request.headers {
            let name = key.lowercased()
            guard !blockedHeaders.contains(name), !name.isEmpty, name.utf8.count <= 64,
                  name.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 58 }),
                  value.utf8.count <= 1024, value.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) else { throw LXMusicSource.Failure.request }
            validatedHeaders.append((key, value))
        }
        var currentBody: Data?
        if let body = request.body {
            guard initialMethod == "POST", body.utf8.count <= 32768, !body.utf8.contains(0) else { throw LXMusicSource.Failure.request }
            currentBody = Data(body.utf8)
        }

        var currentDest = initialDest
        var currentMethod = initialMethod

        for hop in 0...maxRedirects {
            try Task.checkCancellation()
            let route = try LXHTTPSRoute.current(for: currentDest.url)
            var outbound = URLRequest(url: currentDest.url, timeoutInterval: timeout)
            outbound.httpMethod = currentMethod
            outbound.setValue("Untitled", forHTTPHeaderField: "User-Agent")
            for (key, value) in validatedHeaders {
                outbound.setValue(value, forHTTPHeaderField: key)
            }
            outbound.httpBody = currentMethod == "POST" ? currentBody : nil

            let response: LXHTTPResponse
            switch route {
            case .direct:
                let address = try await currentDest.publicAddress()
                try Task.checkCancellation()
                response = try await direct(outbound, id: id, address: address, timeout: request.timeout)
            case .systemProxy(let host, let port):
                // Do not force local DNS lookup when a system proxy handles resolution.
                if currentDest.url.scheme?.lowercased() == "http" {
                    response = try await direct(outbound, id: id, address: nil, timeout: request.timeout, proxy: "\(host):\(port)")
                } else {
                    response = try await proxied(outbound, id: id, timeout: timeout)
                }
            }

            if hop < maxRedirects,
               let status = response.statusCode, [301, 302, 303, 307, 308].contains(status),
               let location = response.headers?["location"], !location.isEmpty,
               let resolved = URL(string: location, relativeTo: currentDest.url)?.absoluteURL,
               let nextDest = LXPublicHTTPS(resolved.absoluteString) {
                if [301, 302, 303].contains(status) && currentMethod == "POST" {
                    currentMethod = "GET"
                    currentBody = nil
                }
                currentDest = nextDest
                continue
            }
            return response
        }
        throw LXMusicSource.Failure.request
    }

    private static func proxied(_ request: URLRequest, id: Int, timeout: TimeInterval) async throws -> LXHTTPResponse {
        let session = URLSession(configuration: LXHTTPSRoute.proxyConfiguration(timeout: timeout),
                                 delegate: LXProxySessionDelegate(allowPublicRedirects: false), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= bodyLimit else { throw LXMusicSource.Failure.request }
        let headers = http.allHeaderFields.compactMap { key, value -> (String, String)? in
            guard let key = key as? String, let value = value as? String else { return nil }
            return (key, value)
        }
        let safeHeaders = try responseHeaders(headers, status: http.statusCode)
        var body = Data()
        for try await byte in bytes {
            guard body.count < bodyLimit else { throw LXMusicSource.Failure.request }
            body.append(byte)
        }
        return .init(id: id, statusCode: http.statusCode, headers: safeHeaders, body: String(decoding: body, as: UTF8.self))
    }

    private static func direct(_ request: URLRequest, id: Int, address: String?, timeout: Int, proxy: String? = nil) async throws -> LXHTTPResponse {
        guard let url = request.url, let method = request.httpMethod else { throw LXMusicSource.Failure.request }
        let secure = url.scheme?.lowercased() != "http"
        let port = url.port ?? (secure ? 443 : 80)
        var configuration = ["silent", "globoff", "include", "compressed", "proto = \"=http,https\"", "max-redirs = 0",
                             "max-time = \(request.timeoutInterval)", "max-filesize = \(bodyLimit)"]
        configuration.append(option("url", url.absoluteString))
        if let proxy {
            configuration.append(option("proxy", "http://\(proxy)"))
        } else if let address {
            let endpoint = address.contains(":") ? "[\(address)]" : address
            configuration.append(option("connect-to", ":\(port):\(endpoint):\(port)"))
        }
        configuration.append(option("request", method))
        if method == "HEAD" { configuration.append("head") }
        for (key, value) in request.allHTTPHeaderFields ?? [:] { configuration.append(option("header", "\(key): \(value)")) }
        if let body = request.httpBody { configuration.append(option("data-raw", String(decoding: body, as: UTF8.self))) }
        let input = Data((configuration.joined(separator: "\n") + "\n").utf8)
        let curl = try LXProcess(URL(fileURLWithPath: "/usr/bin/curl"), arguments: ["--disable", "--config", "-"])
        let result = try await curl.bounded(by: .milliseconds(timeout + 250)) {
            try await curl.write(input)
            try await curl.closeInput()
            return try await curl.readAll(limit: bodyLimit + headerLimit)
        }
        guard curl.exitStatus == 0 else { throw LXMusicSource.Failure.request }
        let parsed = try parseRawResponse(result)
        return .init(id: id, statusCode: parsed.status, headers: parsed.headers, body: String(decoding: parsed.body, as: UTF8.self))
    }

    fileprivate static func option(_ key: String, _ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\u{0B}", with: "\\v")
        return "\(key) = \"\(escaped)\""
    }

    fileprivate static func parseRawResponse(_ bytes: Data) throws -> (status: Int, headers: [String: String], body: Data) {
        let separator = Data([13, 10, 13, 10])
        var start = bytes.startIndex
        while let end = bytes.range(of: separator, in: start..<bytes.endIndex), end.lowerBound <= headerLimit {
            let lines = String(decoding: bytes[start..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let statusLine = lines.first?.split(separator: " ") ?? []
            guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/"), let status = Int(statusLine[1]) else { break }
            start = end.upperBound
            if (100...199).contains(status) { continue }
            guard bytes.endIndex - start <= bodyLimit else { break }
            let headers = lines.dropFirst().compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
            return (status, try responseHeaders(headers, status: status), Data(bytes[start...]))
        }
        throw LXMusicSource.Failure.request
    }

    private static func responseHeaders(_ headers: [(String, String)], status: Int) throws -> [String: String] {
        guard (200...599).contains(status) else { throw LXMusicSource.Failure.request }
        var size = 0
        var safe: [String: String] = [:]
        for (key, value) in headers {
            size += key.utf8.count + value.utf8.count
            guard size <= headerLimit else { throw LXMusicSource.Failure.request }
            let name = key.lowercased()
            if name != "set-cookie", name != "set-cookie2" { safe[name] = value }
        }
        return safe
    }
}

private final class LXProcess: Sendable {
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let readQueue = DispatchQueue(label: "com.untitled.app.lx-read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "com.untitled.app.lx-write", qos: .userInitiated)
    private struct Exit {
        var status: Int32?
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let buffered = OSAllocatedUnfairLock(initialState: Data())
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let exit = OSAllocatedUnfairLock(initialState: Exit())

    init(_ executable: URL, arguments: [String] = []) throws {
        let stdin = Pipe(), stdout = Pipe()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw LXMusicSource.Failure.helper }
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = [:]
        process.standardInput = stdin.fileHandleForReading
        process.standardOutput = stdout.fileHandleForWriting
        process.standardError = FileHandle.nullDevice
        let exit = self.exit
        process.terminationHandler = { child in
            let waiter = exit.withLock { state in
                state.status = child.terminationStatus
                let waiter = state.waiter
                state.waiter = nil
                return waiter
            }
            waiter?.resume()
        }
        do { try process.run() } catch { throw LXMusicSource.Failure.helper }
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
    }

    var exitStatus: Int32? { exit.withLock { $0.status } }
    var isRunning: Bool { exit.withLock { $0.status == nil } && !stopped.withLock { $0 } }

    func bounded<Result: Sendable>(by duration: Duration, _ operation: @escaping @Sendable () async throws -> Result) async throws -> Result {
        let outcome: Swift.Result<Result, any Error>
        do {
            let value = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Result.self) { group in
                    group.addTask(operation: operation)
                    group.addTask {
                        try await Task.sleep(for: duration)
                        throw LXMusicSource.Failure.deadline
                    }
                    defer { group.cancelAll() }
                    do {
                        guard let result = try await group.next() else { throw LXMusicSource.Failure.helper }
                        return result
                    } catch {
                        stop()
                        throw error
                    }
                }
            } onCancel: { stop() }
            outcome = .success(value)
        } catch { outcome = .failure(error) }
        await withCheckedContinuation { continuation in
            let finished = exit.withLock { state in
                guard state.status == nil else { return true }
                state.waiter = continuation
                return false
            }
            if finished { continuation.resume() }
        }
        try Task.checkCancellation()
        return try outcome.get()
    }

    func stop() {
        stopped.withLock { done in
            guard !done else { return }
            done = true
            try? input.close()
            if process.isRunning { process.terminate() }
        }
    }

    func send<Message: Encodable & Sendable>(_ message: Message) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(message)
        data.append(10)
        try await write(data)
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            writeQueue.async { continuation.resume(with: Swift.Result { try self.input.write(contentsOf: data) }) }
        }
    }

    func closeInput() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            writeQueue.async { continuation.resume(with: Swift.Result { try self.input.close() }) }
        }
    }

    func readLine(limit: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async {
                continuation.resume(with: Swift.Result {
                    try self.buffered.withLock { buffer in
                        while true {
                            if let newline = buffer.firstIndex(of: 10), newline < limit {
                                let line = Data(buffer[..<newline])
                                buffer = Data(buffer[buffer.index(after: newline)...])
                                return line
                            }
                            guard buffer.count < limit else { throw LXMusicSource.Failure.helper }
                            let data = self.output.availableData
                            guard !data.isEmpty else { throw LXMusicSource.Failure.helper }
                            buffer.append(data)
                        }
                    }
                })
            }
        }
    }

    func readAll(limit: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async {
                continuation.resume(with: Swift.Result {
                    var result = Data()
                    while true {
                        let bytes = self.output.availableData
                        if bytes.isEmpty { return result }
                        guard bytes.count <= limit - result.count else { throw LXMusicSource.Failure.request }
                        result.append(bytes)
                    }
                })
            }
        }
    }
}
