import Foundation
import UntitledCore

/// Native Doubao Input Method ASR wire protocol observed from the official
/// Android 1.5.11 package. It is independent of the web VoiceGenie service.
enum DoubaoIMEASRProtocol {
    // Public identifiers embedded in the official Input Method client, not account credentials.
    static let appKey = "OrnqKvSSrs"
    static let namespace = "ASR"
    static let gateway = URL(string: "wss://frontierx-audio-ime.doubao.com/api/v1/ws")!
    static let tokenURL = URL(string: "https://ime.oceancloudapi.com/api/v1/user/get_config")!
    static let tokenResource = "asr.online"
    static let tokenBody = Data(#"{"sami_app_key":"OrnqKvSSrs"}"#.utf8)
    static let tokenResponseBytes = 64 * 1024
    static let tokenBytes = 8 * 1024
    static let successStatusCode: UInt64 = 20_000_000
    static let maximumResults = 128

    struct Message: Sendable {
        var taskID = ""
        var messageID = ""
        var namespace = ""
        var event = ""
        var statusCode: UInt64?
        var statusText = ""
        var payload = ""
    }

    struct Payload: Decodable, Sendable {
        struct Result: Decodable, Sendable {
            let text: String
            let isInterim: Bool?
            let isVADFinished: Bool?
            let streamASRFinish: Bool?

            private enum CodingKeys: String, CodingKey {
                case text
                case isInterim = "is_interim"
                case isVADFinished = "is_vad_finished"
                case streamASRFinish = "stream_asr_finish"
            }
        }

        let results: [Result]?
    }

    /// `WebSocketRequest` field numbers verified from the generated parser/serializer.
    /// 1 token, 2 appkey, 3 namespace, 4 version, 5 event, 6 payload,
    /// 7 audio bytes, 8 task_id, 9 seq_id, 10 session_id.
    static func request(
        _ event: String,
        taskID: String,
        token: String,
        payload: String? = "{}",
        audio: Data? = nil,
        sequence: Int? = nil
    ) -> Data {
        var data = Data()
        func string(_ number: Int, _ value: String) {
            appendField(number, Data(value.utf8), into: &data)
        }
        string(1, token)
        string(2, appKey)
        string(3, namespace)
        string(5, event)
        if let payload { string(6, payload) }
        if let audio { appendField(7, audio, into: &data) }
        string(8, taskID)
        if let sequence, sequence >= 0 {
            data.append(contentsOf: varint(UInt64(9 << 3)))
            data.append(contentsOf: varint(UInt64(sequence)))
        }
        return data
    }

    static func tokenRequest(requestID: String = UUID().uuidString.lowercased()) -> URLRequest {
        var request = URLRequest(url: tokenURL, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = tokenBody
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1.5.11", forHTTPHeaderField: "app_version")
        request.setValue("401734", forHTTPHeaderField: "app_id")
        request.setValue("Android", forHTTPHeaderField: "os_type")
        request.setValue(tokenResource, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(appKey, forHTTPHeaderField: "X-Api-App-Key")
        request.setValue("", forHTTPHeaderField: "X-Api-Token")
        request.setValue(requestID, forHTTPHeaderField: "X-Api-Request-Id")
        request.setValue("-1", forHTTPHeaderField: "X-Api-Sequence")
        return request
    }

    static func fetchToken(using session: URLSession) async throws -> (token: String, expiration: Date) {
        let request = tokenRequest()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw PluginError.network("无法取得豆包输入法语音令牌，请检查网络后重试。")
        }
        guard let http = response as? HTTPURLResponse else {
            throw PluginError.invalid("豆包输入法令牌响应无效，服务可能已更新。")
        }
        guard http.statusCode == 200 else {
            throw PluginError.network("豆包输入法语音令牌服务暂时不可用（HTTP \(http.statusCode)）。")
        }
        return try parseTokenResponse(data)
    }

    static func parseTokenResponse(_ data: Data, now: Date = Date()) throws -> (token: String, expiration: Date) {
        guard data.count <= tokenResponseBytes else {
            throw PluginError.invalid("豆包输入法令牌响应超过大小预算。")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PluginError.invalid("豆包输入法令牌响应无法解析，服务可能已更新。")
        }
        let payload = (root["data"] as? [String: Any]) ?? (root["Data"] as? [String: Any])
        guard let token = payload?["sami_token"] as? String,
              !token.isEmpty, token.utf8.count <= tokenBytes else {
            throw PluginError.invalid("豆包输入法令牌响应缺少有效令牌，服务可能已更新。")
        }
        return (token, tokenExpiration(token) ?? now.addingTimeInterval(1800))
    }

    /// Decodes only the unverified JWT expiry for cache refresh scheduling. The token is
    /// never logged or persisted, and signature verification belongs to the service.
    static func tokenExpiration(_ token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty else { return nil }
        guard let payload = base64URLDecode(String(parts[1])),
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let exp = object["exp"] as? NSNumber else { return nil }
        let time = exp.doubleValue
        guard time.isFinite, time > 0 else { return nil }
        return Date(timeIntervalSince1970: time)
    }

    static func decode(_ data: Data) throws -> Message {
        guard data.count <= DoubaoASRLimits.messageBytes else { throw invalid() }
        let bytes = [UInt8](data)
        var offset = 0, result = Message()
        func integer() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<10 {
                guard offset < bytes.count else { throw invalid() }
                let byte = bytes[offset]; offset += 1
                guard index != 9 || byte <= 1 else { throw invalid() }
                value |= UInt64(byte & 127) << (index * 7)
                if byte & 128 == 0 { return value }
            }
            throw invalid()
        }
        while offset < bytes.count {
            let tag = try integer(), number = Int(tag >> 3), wire = Int(tag & 7)
            guard number > 0 else { throw invalid() }
            if wire == 0 {
                let value = try integer()
                if number == 5 { result.statusCode = value }
                else if [1, 2, 3, 4, 6, 7].contains(number) { throw invalid() }
                continue
            }
            guard wire == 1 || wire == 2 || wire == 5 else { throw invalid() }
            let length = try wire == 2 ? integer() : UInt64(wire == 1 ? 8 : 4)
            guard length <= UInt64(bytes.count - offset) else { throw invalid() }
            let end = offset + Int(length)
            if [1, 2, 3, 4, 6, 7].contains(number) {
                guard wire == 2, let value = String(bytes: bytes[offset..<end], encoding: .utf8) else {
                    throw invalid()
                }
                switch number {
                case 1: result.taskID = value
                case 2: result.messageID = value
                case 3: result.namespace = value
                case 4: result.event = value
                case 6: result.statusText = value
                default: result.payload = value
                }
            } else if number == 5 {
                throw invalid()
            }
            offset = end
        }
        return result
    }

    static func decodePayload(_ payload: String) throws -> Payload {
        guard payload.utf8.count <= DoubaoASRLimits.messageBytes else {
            throw PluginError.invalid("豆包输入法语音结果超过大小预算。")
        }
        do {
            let value = try JSONDecoder().decode(Payload.self, from: Data(payload.utf8))
            if let results = value.results, results.count > maximumResults {
                throw PluginError.invalid("豆包输入法返回了过多语音结果。")
            }
            return value
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.invalid("豆包输入法语音结果无法解析，已停止听写。")
        }
    }

    static func makeDeviceID() -> String {
        var generator = SystemRandomNumberGenerator()
        var digits = ""
        digits.append(Character(String(Int.random(in: 1...9, using: &generator))))
        for _ in 1..<16 {
            digits.append(Character(String(Int.random(in: 0...9, using: &generator))))
        }
        return digits
    }

    private static func appendField(_ number: Int, _ value: Data, into data: inout Data) {
        data.append(contentsOf: varint(UInt64(number << 3 | 2)))
        data.append(contentsOf: varint(UInt64(value.count)))
        data.append(value)
    }

    private static func varint(_ value: UInt64) -> [UInt8] {
        var value = value, bytes: [UInt8] = []
        repeat {
            bytes.append(UInt8(value & 127) | (value > 127 ? 128 : 0))
            value >>= 7
        } while value != 0
        return bytes
    }

    private static func base64URLDecode(_ string: String) -> Data? {
        var value = string.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = value.count % 4
        if remainder == 1 { return nil }
        if remainder != 0 { value += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: value)
    }

    private static func invalid() -> PluginError {
        .invalid("豆包输入法语音协议响应无效，服务可能已更新。")
    }
}

struct DoubaoIMETranscript: Sendable {
    private(set) var text = ""
    private(set) var finalText: String?
    private(set) var hasFinal = false

    /// Uses the first (whole-session, formatted) result. Detail/raw rows are not appended.
    @discardableResult
    mutating func consume(_ payload: String) throws -> Bool {
        let value = try DoubaoIMEASRProtocol.decodePayload(payload)
        guard let head = value.results?.first else { return false }
        guard let isInterim = head.isInterim else {
            throw PluginError.invalid("豆包输入法语音结果缺少定稿状态，已停止听写。")
        }
        guard head.text.utf16.count <= DoubaoASRLimits.textLength else {
            throw PluginError.invalid("听写文字超过长度预算，请分段输入。")
        }
        if hasFinal && isInterim { return false }
        let changed = text != head.text || (isInterim == false && (!hasFinal || finalText != head.text))
        text = head.text
        if isInterim == false {
            hasFinal = true
            finalText = head.text
        }
        return changed
    }
}
