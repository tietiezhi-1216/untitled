import Foundation
import Security
import UntitledCore

enum WeChatASRProtocol {
    static let httpsHost = "https://wetype.weixin.qq.com"
    static let hostHeader = "wetype.weixin.qq.com"
    static let wsURL = "wss://wetype.weixin.qq.com/"
    static let wsSubprotocol = "wxws_pb"
    static let wsUserAgent = "WebSocket++/0.8.1"

    static let version = "4.0.1.59407"
    static let osType = "1"
    static let systemVersion = "31"
    static let packageType = "2"
    static let salt = "aI0wC6qT1nB3nN5r"
    static let channelKey = "G7E1C8B0D7D7E4L3J2U9D6W0B2M8Q6O5"
    static let brand = "Xiaomi"
    static let model = "Redmi"
    static let device = "gauguinpro"
    static let sdk = "sdk 31"
    static let appName = "com.miui.notes"

    static let openNotifyCmdID = 8074
    static let recognizeCmdID = 4547
    static let oauthTaskID = 2_147_483_646
    static let genUinTaskID = 2_147_483_645

    static let defaultPacketBytes = 3960
    static let minPacketBytes = 256
    static let maxPacketBytes = 65_536
    static let defaultPacketIntervalMs = 100
    static let minPacketIntervalMs = 30
    static let maxPacketIntervalMs = 240
    static let minConcurrentUploads = 2
    static let maxConcurrentUploads = 4
    static let uploadMaxAttempts = 3
    static let uploadRetryDelayMilliseconds = 80
    static let sessionCacheTTLSeconds: Double = 900.0
    static let standbyCredentialRefreshSeconds: Double = 720.0
    static let standbyPingIntervalSeconds: Double = 45.0
    static let standbyMaxSocketAgeSeconds: Double = 600.0
    static let standbyRapidDisconnectSeconds: Double = 15.0
    static let standbyBackoffSeconds: [Double] = [5.0, 15.0, 30.0, 60.0, 120.0]
}

struct WeChatBootstrapCredentials: Sendable {
    let uin: UInt64
    let scene1AESKey: String
    let scene2AESKey: String
    let clockSkewMs: Int64
    var taskID: Int
    let createdAt: ContinuousClock.Instant

    init(
        uin: UInt64,
        scene1AESKey: String,
        scene2AESKey: String,
        clockSkewMs: Int64,
        taskID: Int? = nil,
        createdAt: ContinuousClock.Instant = .now
    ) {
        self.uin = uin
        self.scene1AESKey = scene1AESKey
        self.scene2AESKey = scene2AESKey
        self.clockSkewMs = clockSkewMs
        if let taskID {
            self.taskID = taskID
        } else {
            self.taskID = Int.random(in: 1000...25_000) * 2
        }
        self.createdAt = createdAt
    }

    mutating func nextTaskID() -> Int {
        taskID += 2
        return taskID
    }

    func currentTimestampMs(now: Date = Date()) -> Int64 {
        Int64(now.timeIntervalSince1970 * 1000) + clockSkewMs
    }

    func isValid(
        at now: ContinuousClock.Instant = .now,
        ttl: Duration = .seconds(WeChatASRProtocol.sessionCacheTTLSeconds)
    ) -> Bool {
        createdAt.duration(to: now) < ttl
    }

    func newVoiceID(nowEpochMicros: UInt64? = nil) -> String {
        let uinPart = String(format: "%06llu", uin % 1_000_000)
        let micros = nowEpochMicros ?? UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000))
        let tsPart = String(format: "%014llu", micros % 100_000_000_000_000)
        var nonceBytes = [UInt8](repeating: 0, count: 4)
        let status = SecRandomCopyBytes(kSecRandomDefault, nonceBytes.count, &nonceBytes)
        let rawNonce: UInt32
        if status == errSecSuccess {
            rawNonce = (UInt32(nonceBytes[0]) << 24)
                | (UInt32(nonceBytes[1]) << 16)
                | (UInt32(nonceBytes[2]) << 8)
                | UInt32(nonceBytes[3])
        } else {
            rawNonce = UInt32.random(in: 0..<1_000_000)
        }
        let noncePart = String(format: "%06u", rawNonce % 1_000_000)
        return uinPart + tsPart + noncePart
    }
}

/// Ephemeral in-memory credential lease (default TTL 900s). Holds zero sockets, timers, or background tasks.
@MainActor final class WeChatASRSessionCache {
    static let shared = WeChatASRSessionCache()
    private var cached: WeChatBootstrapCredentials?

    init() {}

    func takeIfValid(now: ContinuousClock.Instant = .now) -> WeChatBootstrapCredentials? {
        guard let credentials = cached else { return nil }
        cached = nil
        guard credentials.isValid(at: now) else { return nil }
        return credentials
    }

    func store(_ credentials: WeChatBootstrapCredentials) {
        cached = credentials
    }

    func clear() {
        cached = nil
    }
}

struct WeChatRecognizeResponse: Equatable, Sendable {
    let voiceID: String
    let seq: UInt64?
    let rawText: String
    let polishedText: String
    let aggressivePolishedText: String
    let endFlag: UInt64?
    let intervalMs: UInt64?
    let maxPacketSize: UInt64?
    let endReqSeq: UInt64?
    let asrProgress: UInt64?
    let basicPolishProgress: UInt64?
    let aggressivePolishProgress: UInt64?

    var bestNonEmptyText: String {
        if !rawText.isEmpty { return rawText }
        if !polishedText.isEmpty { return polishedText }
        return aggressivePolishedText
    }
}

/// Tracks incremental ASR drafts, basic/aggressive polish promotion, and terminal completion.
struct WeChatTranscriptState: Sendable {
    private struct Order: Comparable, Sendable {
        let acknowledged: UInt64
        let seq: Int64

        static func < (lhs: Order, rhs: Order) -> Bool {
            lhs.acknowledged < rhs.acknowledged || (lhs.acknowledged == rhs.acknowledged && lhs.seq < rhs.seq)
        }
    }

    private(set) var packetLimit = WeChatASRProtocol.defaultPacketBytes
    private(set) var packetIntervalMs = WeChatASRProtocol.defaultPacketIntervalMs
    private(set) var endSequence: UInt64?
    private(set) var currentText = ""
    private(set) var isPolished = false
    private(set) var asrEnded = false
    private(set) var isTerminal = false
    private(set) var recognitionRevision = 0

    private var progressOrder = Order(acknowledged: 0, seq: -1)
    private var textOrder = Order(acknowledged: 0, seq: -1)
    private var aggressivePolishApplied = false
    private var basicPolishProgress: UInt64?
    private var aggressivePolishProgress: UInt64?

    mutating func markEndSent(sequence: UInt64) {
        endSequence = sequence
        if basicPolishProgress != 2 { basicPolishProgress = nil }
        if aggressivePolishProgress != 2 { aggressivePolishProgress = nil }
    }

    @discardableResult
    mutating func accept(_ response: WeChatRecognizeResponse, voiceID: String) throws -> Bool {
        guard response.voiceID == voiceID else { return false }
        let previousText = currentText
        let previousProgress = (progressOrder.acknowledged, basicPolishProgress, aggressivePolishProgress, asrEnded, isTerminal)

        if let maxSize = response.maxPacketSize, maxSize > 0 {
            packetLimit = min(WeChatASRProtocol.maxPacketBytes, max(WeChatASRProtocol.minPacketBytes, Int(maxSize)))
        }
        if let interval = response.intervalMs {
            packetIntervalMs = min(WeChatASRProtocol.maxPacketIntervalMs, max(WeChatASRProtocol.minPacketIntervalMs, Int(interval)))
        }

        let acknowledged = response.endReqSeq ?? 0
        let seq = response.seq.map { Int64(min($0, UInt64(Int64.max))) } ?? -1
        let order = Order(acknowledged: acknowledged, seq: seq)
        let afterLastPacket = endSequence.map { acknowledged >= $0 } ?? false
        let currentProgress = order >= progressOrder && (endSequence == nil || afterLastPacket)
        if currentProgress {
            progressOrder = order
        }

        func updatePolishProgress(_ existing: inout UInt64?, incoming: UInt64?) {
            guard let incoming else { return }
            if afterLastPacket && incoming == 1 {
                existing = 1
            } else if currentProgress && (incoming == 1 || incoming == 2 || incoming == 3) {
                if !afterLastPacket || existing != 1 {
                    existing = incoming
                }
            }
        }
        updatePolishProgress(&basicPolishProgress, incoming: response.basicPolishProgress)
        updatePolishProgress(&aggressivePolishProgress, incoming: response.aggressivePolishProgress)

        let text = response.polishedText.isEmpty ? response.rawText : response.polishedText
        let finalBasic = afterLastPacket && !response.polishedText.isEmpty && response.basicPolishProgress == 1
        if !text.isEmpty && !aggressivePolishApplied && (order >= textOrder || finalBasic) {
            guard text.utf16.count <= DoubaoASRLimits.textLength else {
                throw PluginError.invalid("微信听写返回文本超过长度上限。")
            }
            textOrder = max(textOrder, order)
            currentText = text
            isPolished = !response.polishedText.isEmpty && response.polishedText != response.rawText
        }

        if afterLastPacket && !response.aggressivePolishedText.isEmpty && response.aggressivePolishProgress == 1 {
            guard response.aggressivePolishedText.utf16.count <= DoubaoASRLimits.textLength else {
                throw PluginError.invalid("微信听写返回文本超过长度上限。")
            }
            currentText = response.aggressivePolishedText
            isPolished = true
            aggressivePolishApplied = true
        }

        if afterLastPacket {
            let ended = (response.asrProgress == 1) || ((response.endFlag ?? 0) > 0)
            asrEnded = asrEnded || ended
            let waitingPolish = (basicPolishProgress == 2) || (aggressivePolishProgress == 2)
            if asrEnded && !waitingPolish {
                isTerminal = true
            }
        }

        let textChanged = currentText != previousText
        let progress = (progressOrder.acknowledged, basicPolishProgress, aggressivePolishProgress, asrEnded, isTerminal)
        if textChanged || progress != previousProgress {
            recognitionRevision += 1
        }
        return textChanged
    }

    func finalText(afterFinish: Bool, hadAudio: Bool) throws -> String {
        guard afterFinish else {
            throw PluginError.invalid("微信未确认定稿。已收到的草稿保留在面板中。")
        }
        if !hadAudio {
            return ""
        }
        guard isTerminal else {
            throw PluginError.invalid("微信未确认定稿。已收到的草稿保留在面板中。")
        }
        return currentText
    }
}

extension WeChatASRProtocol {
    static func buildWebSocketRequest(timeout: TimeInterval = 8) -> URLRequest {
        var request = URLRequest(url: URL(string: wsURL)!, timeoutInterval: timeout)
        request.setValue(wsSubprotocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        request.setValue(wsUserAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    static func signedHeaders(
        body: Data,
        cmdID: String,
        subCmdID: String,
        scene: Int,
        taskID: Int,
        identity: String,
        timestampMs: Int64,
        extra: [String: String] = [:]
    ) throws -> [String: String] {
        let ts = String(timestampMs)
        let traceID = try WeChatSigning.randomLowercaseASCII(count: 16)
        let bodyMD5 = WeChatSigning.md5HexUpper(body)
        let sign = WeChatSigning.sign(
            osType: osType,
            version: version,
            scene: String(scene),
            cmdID: cmdID,
            subCmdID: subCmdID,
            timestamp: ts,
            bodyMD5: bodyMD5,
            identity: identity,
            traceID: traceID,
            taskID: String(taskID),
            salt: salt
        )
        var headers: [String: String] = [
            "kb-ostype": osType,
            "kb-version": version,
            "kb-systemversion": systemVersion,
            "kb-packagetype": packageType,
            "kb-timestamp": ts,
            "kb-bodymd5": bodyMD5,
            "kb-traceid": traceID,
            "kb-taskid": String(taskID),
            "kb-scene": String(scene),
            "kb-sign": sign,
            "kb-compressiontype": "1",
            "content-type": "application/octet-stream",
            "use_debugnet": "0",
            "user-agent": "",
        ]
        for (key, value) in extra {
            headers[key] = value
        }
        return headers
    }

    static func buildTimestampRequest(
        scene: Int,
        uin: UInt64,
        taskID: Int,
        timestampMs: Int64
    ) throws -> URLRequest {
        let body = Data()
        let uinString = String(uin)
        let headers = try signedHeaders(
            body: body,
            cmdID: "0",
            subCmdID: "0",
            scene: scene,
            taskID: taskID,
            identity: uinString,
            timestampMs: timestampMs,
            extra: [
                "kb-uin": uinString,
                "kb-sharedkeysuffix": "",
                "kb-cmdid": "0",
                "kb-subcmdid": "0",
            ]
        )
        return makePostRequest(path: "/timestamp", body: body, headers: headers, timeout: 10)
    }

    static func buildOAuthRequest(
        scene: Int,
        publicKeyHex: String,
        serverPublicKeyHex: String,
        deviceCode: String,
        uin: UInt64,
        renew: Bool,
        timestampMs: Int64
    ) throws -> URLRequest {
        var plain = Data()
        plain.append(WeChatProtobuf.encodeField(1, string: publicKeyHex))
        plain.append(WeChatProtobuf.encodeField(2, string: renew ? serverPublicKeyHex : ""))
        plain.append(WeChatProtobuf.encodeField(3, varint: renew ? 0 : 1))
        plain.append(WeChatProtobuf.encodeField(4, string: "AND\(brand);\(model);\(deviceCode)"))
        if renew {
            plain.append(WeChatProtobuf.encodeField(5, varint: uin))
        } else {
            plain.append(WeChatProtobuf.encodeField(6, string: ""))
        }
        plain.append(WeChatProtobuf.encodeField(7, string: ""))
        plain.append(WeChatProtobuf.encodeField(8, string: "\(brand);\(model);\(device);;\(sdk);PHONE"))
        plain.append(WeChatProtobuf.encodeField(9, string: ""))

        let body = try WeChatAES.encrypt(plain, key: channelKey)
        let uinString = (renew || uin > 0) ? String(uin) : "0"
        let headers = try signedHeaders(
            body: body,
            cmdID: "",
            subCmdID: "",
            scene: scene,
            taskID: oauthTaskID,
            identity: "",
            timestampMs: timestampMs,
            extra: [
                "kb-uin": uinString,
                "kb-devicecoderestrictionv2": "1",
            ]
        )
        return makePostRequest(path: "/oauth_pubkey_v2", body: body, headers: headers, timeout: 10)
    }

    static func parseOAuthResponse(_ encryptedBody: Data) throws -> (serverPublicKeyHex: String, genToken: String) {
        let decrypted = try WeChatAES.decrypt(encryptedBody, key: channelKey)
        let fields = try WeChatProtobuf.decode(decrypted)
        let serverPub = fields.last(where: { $0.number == 2 })?.bytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let token = fields.last(where: { $0.number == 4 })?.bytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        guard !serverPub.isEmpty else {
            throw PluginError.invalid("微信握手响应缺少服务器公钥。")
        }
        return (serverPub, token)
    }

    static func buildGenUinRequest(
        scene: Int,
        deviceCode: String,
        serverPublicKeyHex: String,
        genToken: String,
        aesKey: String,
        timestampMs: Int64
    ) throws -> URLRequest {
        var plain = Data()
        plain.append(WeChatProtobuf.encodeField(1, string: deviceCode))
        plain.append(WeChatProtobuf.encodeField(2, string: serverPublicKeyHex))
        plain.append(WeChatProtobuf.encodeField(3, string: ""))
        plain.append(WeChatProtobuf.encodeField(4, string: "\(brand);\(model);\(device)"))

        let body = try WeChatAES.encrypt(plain, key: aesKey)
        let headers = try signedHeaders(
            body: body,
            cmdID: "",
            subCmdID: "",
            scene: scene,
            taskID: genUinTaskID,
            identity: genToken,
            timestampMs: timestampMs,
            extra: [
                "kb-devicecoderestrictionv2": "1",
                "kb-genuintoken": genToken,
            ]
        )
        return makePostRequest(path: "/gen_uin_v2", body: body, headers: headers, timeout: 10)
    }

    static func parseGenUinResponse(_ encryptedBody: Data, aesKey: String) throws -> UInt64 {
        let decrypted = try WeChatAES.decrypt(encryptedBody, key: aesKey)
        let fields = try WeChatProtobuf.decode(decrypted)
        guard let uin = fields.last(where: { $0.number == 2 })?.varint, uin > 0 else {
            throw PluginError.invalid("微信设备注册未返回有效标识。")
        }
        return uin
    }

    static func buildOpenNotifyWSFrame(
        credentials: WeChatBootstrapCredentials,
        seq: Int = 20,
        timestampMs: Int64? = nil
    ) throws -> Data {
        let body = try WeChatAES.encrypt(WeChatSnappy.compress(Data()), key: credentials.scene2AESKey)
        let ts = timestampMs ?? credentials.currentTimestampMs()
        let suffix = String(credentials.scene2AESKey.suffix(4))
        let headers = try signedHeaders(
            body: body,
            cmdID: String(openNotifyCmdID),
            subCmdID: "0",
            scene: 2,
            taskID: seq,
            identity: String(credentials.uin),
            timestampMs: ts,
            extra: [
                "kb-uin": String(credentials.uin),
                "kb-sharedkeysuffix": suffix,
                "kb-cmdid": String(openNotifyCmdID),
                "kb-subcmdid": "0",
                "kb-compressiontype": "1",
                "Content-Length": String(body.count),
                "HOST": hostHeader,
            ]
        )

        let wireHeaderPairs: [(key: String, wireName: String)] = [
            ("kb-uin", "Kb-Uin"),
            ("kb-sharedkeysuffix", "Kb-SharedKeySuffix"),
            ("kb-cmdid", "Kb-CmdId"),
            ("kb-subcmdid", "Kb-SubCmdId"),
            ("kb-ostype", "Kb-OsType"),
            ("kb-version", "Kb-Version"),
            ("kb-systemversion", "Kb-SystemVersion"),
            ("kb-packagetype", "Kb-PackageType"),
            ("use_debugnet", "Use_DebugNet"),
            ("kb-timestamp", "Kb-TimeStamp"),
            ("kb-bodymd5", "Kb-BodyMd5"),
            ("kb-traceid", "Kb-TraceId"),
            ("kb-taskid", "Kb-TaskId"),
            ("kb-scene", "Kb-Scene"),
            ("kb-sign", "Kb-Sign"),
            ("Content-Length", "Content-Length"),
            ("kb-compressiontype", "Kb-CompressionType"),
            ("content-type", "Content-Type"),
            ("HOST", "HOST"),
        ]

        var encodedHeaders = Data()
        for pair in wireHeaderPairs {
            if let value = headers[pair.key] {
                var entry = Data()
                entry.append(WeChatProtobuf.encodeField(1, string: pair.wireName))
                entry.append(WeChatProtobuf.encodeField(2, string: value))
                encodedHeaders.append(WeChatProtobuf.encodeField(5, bytes: entry))
            }
        }

        var httpRequest = Data()
        httpRequest.append(WeChatProtobuf.encodeField(1, string: "POST"))
        httpRequest.append(WeChatProtobuf.encodeField(3, string: "/api_v2"))
        httpRequest.append(WeChatProtobuf.encodeField(4, string: ""))
        httpRequest.append(encodedHeaders)
        httpRequest.append(WeChatProtobuf.encodeField(6, bytes: body))

        var frame = Data()
        frame.append(WeChatProtobuf.encodeField(1, varint: 0))
        frame.append(WeChatProtobuf.encodeField(2, varint: 0))
        frame.append(WeChatProtobuf.encodeField(3, varint: UInt64(seq)))
        frame.append(WeChatProtobuf.encodeField(5, bytes: httpRequest))
        return frame
    }

    static func buildRecognizeHTTPRequest(
        credentials: WeChatBootstrapCredentials,
        voiceID: String,
        chunk: Data,
        sequence: UInt64,
        isEnd: Bool,
        totalBytes: UInt64,
        taskID: Int,
        timestampMs: Int64? = nil
    ) throws -> URLRequest {
        var inner = Data()
        inner.append(WeChatProtobuf.encodeField(2, string: voiceID))
        if !chunk.isEmpty {
            inner.append(WeChatProtobuf.encodeField(4, bytes: chunk))
        }
        inner.append(WeChatProtobuf.encodeField(5, varint: 5))
        if isEnd {
            inner.append(WeChatProtobuf.encodeField(6, varint: 1))
        }
        inner.append(WeChatProtobuf.encodeField(7, varint: sequence))
        inner.append(WeChatProtobuf.encodeField(11, varint: totalBytes))
        inner.append(WeChatProtobuf.encodeField(14, varint: 1))
        inner.append(WeChatProtobuf.encodeField(16, string: appName))
        inner.append(WeChatProtobuf.encodeField(18, bytes: Data([0x0A, 0x01, 0x0A])))
        inner.append(WeChatProtobuf.encodeField(19, varint: 1))
        inner.append(WeChatProtobuf.encodeField(22, bytes: Data([0x20, 0x01])))

        let wrapped = WeChatProtobuf.encodeField(1, bytes: inner)
        let compressed = WeChatSnappy.compress(wrapped)
        let body = try WeChatAES.encrypt(compressed, key: credentials.scene2AESKey)
        let ts = timestampMs ?? credentials.currentTimestampMs()
        let suffix = String(credentials.scene2AESKey.suffix(4))

        let headers = try signedHeaders(
            body: body,
            cmdID: String(recognizeCmdID),
            subCmdID: "0",
            scene: 2,
            taskID: taskID,
            identity: String(credentials.uin),
            timestampMs: ts,
            extra: [
                "kb-uin": String(credentials.uin),
                "kb-sharedkeysuffix": suffix,
                "kb-cmdid": String(recognizeCmdID),
                "kb-subcmdid": "0",
                "kb-compressiontype": "2",
            ]
        )
        return makePostRequest(path: "/api_v2", body: body, headers: headers, timeout: 8)
    }

    static func parseWSAckStatus(_ data: Data) throws -> UInt64? {
        let fields = try WeChatProtobuf.decode(data)
        guard let httpData = fields.last(where: { $0.number == 4 })?.bytes else { return nil }
        let httpFields = try WeChatProtobuf.decode(httpData)
        return httpFields.last(where: { $0.number == 2 })?.varint
    }

    static func parseNotifyPush(_ data: Data, aesKeys: [String]) throws -> WeChatRecognizeResponse? {
        let outer = try WeChatProtobuf.decode(data)
        guard let typeData = outer.last(where: { $0.number == 3 })?.bytes,
              String(data: typeData, encoding: .utf8) == "notify",
              let bodyData = outer.last(where: { $0.number == 4 })?.bytes else {
            return nil
        }
        let bodyFields = try WeChatProtobuf.decode(bodyData)
        guard let ciphertext = bodyFields.last(where: { $0.number == 5 })?.bytes,
              !ciphertext.isEmpty,
              ciphertext.count % 16 == 0 else {
            return nil
        }
        for key in aesKeys {
            guard let plain = try? WeChatAES.decrypt(ciphertext, key: key),
                  let pushFields = try? WeChatProtobuf.decode(plain),
                  let eventType = pushFields.last(where: { $0.number == 1 })?.varint else {
                continue
            }
            if eventType == 13, let payload = pushFields.last(where: { $0.number == 4 })?.bytes {
                return try parseRecognizeResponse(payload)
            }
            return nil
        }
        return nil
    }

    static func parseRecognizeResponse(_ payload: Data) throws -> WeChatRecognizeResponse? {
        guard !payload.isEmpty else { return nil }
        guard payload.count <= DoubaoASRLimits.messageBytes else {
            throw PluginError.invalid("微信听写响应超过大小上限。")
        }

        let candidates: [Data]
        if let decompressed = try? WeChatSnappy.decompress(payload, maxOutputBytes: DoubaoASRLimits.messageBytes) {
            candidates = [decompressed, payload]
        } else {
            candidates = [payload]
        }

        for candidate in candidates {
            guard let topFields = try? WeChatProtobuf.decode(candidate) else { continue }
            var fieldSets: [[WeChatProtobuf.Field]] = [topFields]
            if let wrapped = topFields.last(where: { $0.number == 1 })?.bytes,
               let innerFields = try? WeChatProtobuf.decode(wrapped) {
                fieldSets.append(innerFields)
            }
            for fields in fieldSets {
                guard let voiceData = fields.last(where: { $0.number == 2 })?.bytes,
                      (20...40).contains(voiceData.count),
                      voiceData.allSatisfy({ (48...57).contains($0) }),
                      let voiceID = String(data: voiceData, encoding: .ascii) else {
                    continue
                }
                func trimmedText(_ number: Int) throws -> String {
                    guard let raw = fields.last(where: { $0.number == number })?.bytes,
                          let text = String(data: raw, encoding: .utf8) else {
                        return ""
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.utf16.count <= DoubaoASRLimits.textLength else {
                        throw PluginError.invalid("微信听写返回文本超过长度上限。")
                    }
                    return trimmed
                }
                func uintField(_ number: Int) -> UInt64? {
                    fields.last(where: { $0.number == number })?.varint
                }
                return WeChatRecognizeResponse(
                    voiceID: voiceID,
                    seq: uintField(3),
                    rawText: try trimmedText(4),
                    polishedText: try trimmedText(13),
                    aggressivePolishedText: try trimmedText(15),
                    endFlag: uintField(5),
                    intervalMs: uintField(6),
                    maxPacketSize: uintField(7),
                    endReqSeq: uintField(14),
                    asrProgress: uintField(17),
                    basicPolishProgress: uintField(18),
                    aggressivePolishProgress: uintField(19)
                )
            }
        }
        return nil
    }

    private static func makePostRequest(
        path: String,
        body: Data,
        headers: [String: String],
        timeout: TimeInterval
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: httpsHost + path)!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }
}
