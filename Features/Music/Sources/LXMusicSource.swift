import CFNetwork
import Darwin
import Foundation
import os
import Security

struct LXSourceCapabilities: Codable, Equatable, Sendable {
    let platforms: [String: [String]]
}

enum LXMusicSource {
    private static let helperIdentifier = "com.untitled.app.lx-music-source"
    private static let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/UntitledLXMusicSource")
    private static let active = OSAllocatedUnfairLock(initialState: 0)
    private static let scriptLimit = 2 * 1024 * 1024
    private static let infoLimit = 32 * 1024
    private static let frameLimit = 512 * 1024

    static func inspect(_ script: Data) async throws -> LXSourceCapabilities {
        try await inspect(script, helperURL: helper)
    }

    static func resolve(_ script: Data, platform: String, musicInfo: Data, quality: String) async throws -> URL {
        try await resolve(script, platform: platform, musicInfo: musicInfo, quality: quality, helperURL: helper)
    }

    static func inspect(_ script: Data, helperURL: URL, deadline: Duration = .seconds(30)) async throws -> LXSourceCapabilities {
        let reply = try await run(.init(operation: .inspect, script: scriptText(script)), helperURL: helperURL, deadline: deadline)
        guard reply.kind == .capabilities, let platforms = reply.platforms,
              !platforms.isEmpty, platforms.keys.allSatisfy({ platformsAllowed.contains($0) }),
              platforms.values.allSatisfy({ !$0.isEmpty && Set($0).count == $0.count && qualitiesAllowed.isSuperset(of: $0) }) else {
            throw Failure.noPlayback
        }
        return .init(platforms: platforms)
    }

    static func resolve(_ script: Data, platform: String, musicInfo: Data, quality: String,
                        helperURL: URL, deadline: Duration = .seconds(30)) async throws -> URL {
        guard platformsAllowed.contains(platform), qualitiesAllowed.contains(quality) else { throw Failure.unsupported }
        guard musicInfo.count <= infoLimit, let info = String(data: musicInfo, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: musicInfo)) is [String: Any] else { throw Failure.musicInfo }
        let operation = Payload(operation: .resolve, script: try scriptText(script), platform: platform,
                                quality: quality, musicInfo: info)
        let reply = try await run(operation, helperURL: helperURL, deadline: deadline)
        guard reply.kind == .url, let text = reply.url,
              let destination = LXPublicHTTPS(text) else { throw Failure.badURL }
        _ = try await destination.publicAddress()
        return destination.url
    }

    private static let platformsAllowed: Set<String> = ["kw", "kg", "tx", "wy", "mg"]
    private static let qualitiesAllowed: Set<String> = ["128k", "320k", "flac", "flac24bit"]

    private static func scriptText(_ data: Data) throws -> String {
        guard !data.isEmpty, data.count <= scriptLimit, let script = String(data: data, encoding: .utf8) else {
            throw Failure.scriptFile
        }
        return script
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
            return try await listen(to: child, allowNetwork: true)
        }
    }

    private static func validateHelper(_ url: URL) throws {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any], fields[kSecCodeInfoIdentifier as String] as? String == helperIdentifier,
              let entitlements = fields[kSecCodeInfoEntitlementsDict as String] as? [String: Bool],
              entitlements == ["com.apple.security.app-sandbox": true] else { throw Failure.helper }
    }

    private static func listen(to child: LXProcess, allowNetwork: Bool) async throws -> Reply {
        var requests: [Int: Task<Void, Never>] = [:]
        // Requests can complete while the helper is sending additional frames.
        let outcome: Result<Reply, any Error>
        do {
            outcome = .success(try await readReply(from: child, allowNetwork: allowNetwork, requests: &requests))
        } catch { outcome = .failure(error) }
        child.stop()
        for request in requests.values { request.cancel() }
        for request in requests.values { await request.value }
        return try outcome.get()
    }

    private static func readReply(from child: LXProcess, allowNetwork: Bool,
                                  requests: inout [Int: Task<Void, Never>]) async throws -> Reply {
        for _ in 0..<256 {
            try Task.checkCancellation()
            let line = try await child.readLine(limit: frameLimit)
            guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { throw Failure.helper }
            switch reply.kind {
            case .capabilities, .url: return reply
            case .error: throw reply.code ?? Failure.script
            case .cancel:
                if let id = reply.id { requests[id]?.cancel() }
            case .request:
                guard let id = reply.id, id > 0, requests[id] == nil, requests.count < 16 else { throw Failure.request }
                guard allowNetwork, let request = reply.request else {
                    try await child.send(LXHTTPResponse(id: id, error: true))
                    continue
                }
                requests[id] = Task {
                    let response = (try? await LXHTTP.send(request, id: id)) ?? LXHTTPResponse(id: id, error: true)
                    if !Task.isCancelled { try? await child.send(response) }
                }
            }
        }
        throw Failure.request
    }

    private struct Payload: Encodable, Sendable {
        enum Operation: String, Encodable { case inspect, resolve }
        let operation: Operation
        let script: String
        var platform: String? = nil
        var quality: String? = nil
        var musicInfo: String? = nil
    }

    private struct Reply: Decodable, Sendable {
        enum Kind: String, Decodable { case capabilities, url, error, request, cancel }
        let kind: Kind
        let platforms: [String: [String]]?
        let url: String?
        let code: Failure?
        let id: Int?
        let request: LXHTTPRequest?
    }

    fileprivate enum Failure: String, Decodable, LocalizedError {
        case helper, scriptFile, script, musicInfo, noPlayback, unsupported, playback, badURL, deadline, busy, request

        var errorDescription: String? {
            switch self {
            case .helper: "无法启动隔离的 LX 音源助手，请重新安装 Untitled。"
            case .scriptFile: "请选择不超过 2 MiB 的 UTF-8 LX JavaScript 文件。"
            case .script: "LX 音源脚本执行失败，请检查脚本。"
            case .musicInfo: "这首歌曲的 LX 播放信息无效。"
            case .noPlayback: "LX 音源脚本没有声明可用的在线播放平台和音质。"
            case .unsupported: "LX 音源脚本不支持这个平台或音质。"
            case .playback: "LX 音源脚本无法获取播放地址。"
            case .badURL: "LX 音源脚本需要返回公网 HTTPS 播放地址。"
            case .deadline: "LX 音源脚本执行超时。"
            case .busy: "LX 音源正忙，请稍后再试。"
            case .request: "LX 音源的网络请求无效或超出限制。"
            }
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
        // The default proxy dictionary lets CFNetwork apply the system route using the original HTTPS hostname.
        return configuration
    }
}

private final class LXProxySessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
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

private enum LXHTTP {
    private static let bodyLimit = 512 * 1024
    private static let headerLimit = 24 * 1024
    private static let blockedHeaders: Set<String> = ["host", "content-length", "connection", "proxy-authorization",
                                                      "proxy-connection", "transfer-encoding"]

    static func send(_ request: LXHTTPRequest, id: Int) async throws -> LXHTTPResponse {
        let method = request.method.uppercased()
        guard ["GET", "HEAD", "POST"].contains(method),
              request.headers.count <= 24, (100...30000).contains(request.timeout),
              let destination = LXPublicHTTPS(request.url) else { throw LXMusicSource.Failure.request }
        let route = try LXHTTPSRoute.current(for: destination.url)
        let timeout = Double(request.timeout) / 1000
        var outbound = URLRequest(url: destination.url, timeoutInterval: timeout)
        outbound.httpMethod = method
        outbound.setValue("Untitled", forHTTPHeaderField: "User-Agent")
        for (key, value) in request.headers {
            let name = key.lowercased()
            guard !blockedHeaders.contains(name), !name.isEmpty, name.utf8.count <= 64,
                  name.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 58 }),
                  value.utf8.count <= 1024, value.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) else { throw LXMusicSource.Failure.request }
            outbound.setValue(value, forHTTPHeaderField: key)
        }
        if let body = request.body {
            guard method == "POST", body.utf8.count <= 32768, !body.utf8.contains(0) else { throw LXMusicSource.Failure.request }
            outbound.httpBody = Data(body.utf8)
        }
        let address = try await destination.publicAddress()
        try Task.checkCancellation()
        switch route {
        case .direct:
            return try await direct(outbound, id: id, address: address, timeout: request.timeout)
        case .systemProxy(let host, let port):
            // URLSession is subject to App Transport Security, so plain HTTP requests use curl with the same proxy.
            if destination.url.scheme?.lowercased() == "http" {
                return try await direct(outbound, id: id, address: address, timeout: request.timeout, proxy: "\(host):\(port)")
            }
            return try await proxied(outbound, id: id, timeout: timeout)
        }
    }

    private static func proxied(_ request: URLRequest, id: Int, timeout: TimeInterval) async throws -> LXHTTPResponse {
        let session = URLSession(configuration: LXHTTPSRoute.proxyConfiguration(timeout: timeout), delegate: LXProxySessionDelegate(), delegateQueue: nil)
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

    private static func direct(_ request: URLRequest, id: Int, address: String, timeout: Int, proxy: String? = nil) async throws -> LXHTTPResponse {
        guard let url = request.url, let method = request.httpMethod else { throw LXMusicSource.Failure.request }
        let secure = url.scheme?.lowercased() != "http"
        let port = url.port ?? (secure ? 443 : 80)
        let endpoint = address.contains(":") ? "[\(address)]" : address
        var configuration = ["silent", "globoff", "include", "compressed", "proto = \"=http,https\"", "max-redirs = 0",
                             "max-time = \(request.timeoutInterval)", "max-filesize = \(bodyLimit)"]
        configuration.append(option("url", url.absoluteString))
        if let proxy {
            configuration.append(option("proxy", "http://\(proxy)"))
        } else {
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
        return try response(result, id: id)
    }

    // URLSession would resolve the hostname again. Pin the public IP for the connection while
    // curl keeps the original TLS identity. Pass curl's config over stdin to keep URLs out of argv.
    private static func option(_ key: String, _ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\u{0B}", with: "\\v")
        return "\(key) = \"\(escaped)\""
    }

    private static func response(_ bytes: Data, id: Int) throws -> LXHTTPResponse {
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
            return .init(id: id, statusCode: status, headers: try responseHeaders(headers, status: status),
                         body: String(decoding: bytes[start...], as: UTF8.self))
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
