import Foundation
import Testing
import UntitledCore
@testable import UntitledCore
@testable import UntitledFeatureSpeech

struct DoubaoIMEASRTests {
    @Test func nativeProtobufRequestFieldsMatchObservedWireFormat() {
        let packet = DoubaoIMEASRProtocol.request(
            "TaskRequest", taskID: "task", token: "tok", payload: "{}",
            audio: Data([0x61, 0x62]), sequence: 2
        )
        #expect(packet.range(of: Data([0x0a, 3]) + Data("tok".utf8)) != nil)
        #expect(packet.range(of: Data([0x12, 10]) + Data("OrnqKvSSrs".utf8)) != nil)
        #expect(packet.range(of: Data([0x1a, 3]) + Data("ASR".utf8)) != nil)
        #expect(packet.range(of: Data([0x2a, 11]) + Data("TaskRequest".utf8)) != nil)
        #expect(packet.range(of: Data([0x32, 2]) + Data("{}".utf8)) != nil)
        #expect(packet.range(of: Data([0x3a, 2, 0x61, 0x62])) != nil)
        #expect(packet.range(of: Data([0x42, 4]) + Data("task".utf8)) != nil)
        #expect(packet.range(of: Data([0x48, 2])) != nil)
        let finish = DoubaoIMEASRProtocol.request("FinishSession", taskID: "task", token: "tok", payload: nil)
        #expect(finish.range(of: Data([0x32])) == nil)
        #expect(finish.range(of: Data([0x3a])) == nil)
    }

    @Test func responseDecodeSkipsUnknownFieldsAndRejectsMalformedWire() throws {
        let payload = #"{"results":[{"text":"你好","is_interim":true}]}"#
        var packet = Data()
        append(1, Data("task".utf8), to: &packet)
        append(2, Data("message".utf8), to: &packet)
        append(3, Data("ASR".utf8), to: &packet)
        append(4, Data("SessionStarted".utf8), to: &packet)
        packet.append(Data([0x28]) + varint(20_000_000))
        append(6, Data("OK".utf8), to: &packet)
        append(7, Data(payload.utf8), to: &packet)
        append(11, Data("log-id".utf8), to: &packet)
        packet.append(contentsOf: [0x98, 0x06, 0x01]) // unknown field 99, varint
        let message = try DoubaoIMEASRProtocol.decode(packet)
        #expect(message.taskID == "task")
        #expect(message.messageID == "message")
        #expect(message.namespace == "ASR")
        #expect(message.event == "SessionStarted")
        #expect(message.statusCode == 20_000_000)
        #expect(message.statusText == "OK")
        #expect(message.payload == payload)

        let malformed: [Data] = [
            Data([0x0a, 3, 0x61]),
            Data([0x0a, 1, 0xff]),
            Data([0x08, 0x01]), // known string field with varint wire type
            Data([0x28, 0x80]),
            Data([0x28]) + Data(repeating: 0xff, count: 10),
            Data([0x2a, 0x80]), // bad wire type 2? field 5 is varint, length-delimited invalid
            Data([0x3a, 5, 0x61]),
            Data(repeating: 0, count: DoubaoASRLimits.messageBytes + 1),
        ]
        for value in malformed {
            #expect(throws: (any Error).self) { try DoubaoIMEASRProtocol.decode(value) }
        }
    }

    @Test func transcriptUsesWholeSessionHeadAndExplicitFinal() throws {
        var transcript = DoubaoIMETranscript()
        #expect(try transcript.consume(#"{"results":null,"extra":{"heartbeat_num":1}}"#) == false)
        #expect(try transcript.consume(#"{"results":[],"extra":{}}"#) == false)
        #expect(try transcript.consume(#"{"results":[{"text":"","is_interim":true}],"extra":{}}"#) == false)

        let interim = #"{"results":[{"text":"你好，世界。","is_interim":true},{"text":"你好世界","is_interim":true,"stream_asr_finish":false}],"extra":{"seq_id":12}}"#
        #expect(try transcript.consume(interim) == true)
        #expect(transcript.text == "你好，世界。")
        #expect(transcript.hasFinal == false && transcript.finalText == nil)

        let final = #"{"results":[{"text":"你好，世界。","is_interim":false,"is_vad_finished":true},{"text":"你好世界","is_interim":true,"stream_asr_finish":true,"extra":{"seq_id":18}}],"extra":{"seq_id":18}}"#
        #expect(try transcript.consume(final) == true)
        #expect(transcript.text == "你好，世界。" && transcript.finalText == "你好，世界。")
        #expect(transcript.hasFinal == true)
        #expect(try transcript.consume(interim) == false) // late interim must not regress the final
        #expect(transcript.text == "你好，世界。")

        let revised = #"{"results":[{"text":"你好，世界！","is_interim":false,"is_vad_finished":true}]}"#
        #expect(try transcript.consume(revised) == true)
        #expect(transcript.finalText == "你好，世界！")

        var silent = DoubaoIMETranscript()
        #expect(try silent.consume(#"{"results":[{"text":"","is_interim":false,"is_vad_finished":true}]}"#) == true)
        #expect(silent.hasFinal && silent.finalText == "" && silent.text == "")
    }

    @Test func transcriptAndPayloadBudgetsFailClosed() throws {
        var transcript = DoubaoIMETranscript()
        #expect(throws: (any Error).self) {
            try transcript.consume(#"{"results":[{"text":"缺少状态"}]}"#)
        }
        #expect(throws: (any Error).self) {
            try transcript.consume("not json")
        }
        let tooLong = String(repeating: "字", count: DoubaoASRLimits.textLength + 1)
        let data = try JSONSerialization.data(withJSONObject: ["results": [["text": tooLong, "is_interim": true]]])
        #expect(throws: (any Error).self) {
            try transcript.consume(String(decoding: data, as: UTF8.self))
        }
        let tooMany = (0..<(DoubaoIMEASRProtocol.maximumResults + 1)).map {
            ["text": "\($0)", "is_interim": true] as [String: Any]
        }
        let many = try JSONSerialization.data(withJSONObject: ["results": tooMany])
        #expect(throws: (any Error).self) {
            try transcript.consume(String(decoding: many, as: UTF8.self))
        }
        #expect(throws: (any Error).self) {
            try DoubaoIMEASRProtocol.decodePayload(String(repeating: " ", count: DoubaoASRLimits.messageBytes + 1))
        }
    }

    @Test func tokenResponseAndJWTExpiryParsing() throws {
        let payload = Data(#"{"exp":2000000000,"iat":1999913600,"appkey":"OrnqKvSSrs"}"#.utf8)
        let encoded = base64URL(payload)
        let token = "eyJhbGciOiJFUzI1NiJ9." + encoded + ".sig"
        #expect(DoubaoIMEASRProtocol.tokenExpiration(token) == Date(timeIntervalSince1970: 2_000_000_000))
        #expect(DoubaoIMEASRProtocol.tokenExpiration("not-a-token") == nil)
        #expect(DoubaoIMEASRProtocol.tokenExpiration("a.b.c") == nil)

        let response = Data(#"{"data":{"sami_token":"\#(token)"}}"#.utf8)
        let parsed = try DoubaoIMEASRProtocol.parseTokenResponse(response, now: Date(timeIntervalSince1970: 1000))
        #expect(parsed.token == token)
        #expect(parsed.expiration == Date(timeIntervalSince1970: 2_000_000_000))

        let uppercase = Data(#"{"Data":{"sami_token":"\#(token)"}}"#.utf8)
        #expect(try DoubaoIMEASRProtocol.parseTokenResponse(uppercase).token == token)
        let fallback = Data(#"{"data":{"sami_token":"opaque-token"}}"#.utf8)
        let fixedNow = Date(timeIntervalSince1970: 1000)
        #expect(try DoubaoIMEASRProtocol.parseTokenResponse(fallback, now: fixedNow).expiration
                == fixedNow.addingTimeInterval(1800))
        for bad in [Data("{}".utf8), Data(#"{"data":{"sami_token":""}}"#.utf8), Data("[]".utf8),
                    Data(repeating: 0x20, count: DoubaoIMEASRProtocol.tokenResponseBytes + 1)] {
            #expect(throws: (any Error).self) { try DoubaoIMEASRProtocol.parseTokenResponse(bad) }
        }
        let request = DoubaoIMEASRProtocol.tokenRequest(requestID: "request-id")
        #expect(request.url == DoubaoIMEASRProtocol.tokenURL)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Api-App-Key") == DoubaoIMEASRProtocol.appKey)
        #expect(request.value(forHTTPHeaderField: "X-Api-Request-Id") == "request-id")
        #expect(request.httpBody == DoubaoIMEASRProtocol.tokenBody)
        let did = DoubaoIMEASRProtocol.makeDeviceID()
        #expect(did.count == 16 && did.allSatisfy(\.isNumber) && did.first != "0")
    }

    @Test @MainActor func tokenStoreReusesMemoryCacheAndRefreshesBeforeExpiry() async throws {
        actor Counter {
            private var value = 0
            func next() -> Int { value += 1; return value }
        }
        let counter = Counter()
        let expiration = Date(timeIntervalSince1970: 3000)
        let store = DoubaoIMETokenStore(fetch: { _ in
            let value = await counter.next()
            return ("token-\(value)", expiration)
        })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let first = try await store.token(using: session, now: Date(timeIntervalSince1970: 1000))
        let reused = try await store.token(using: session, now: Date(timeIntervalSince1970: 2000))
        #expect(first == "token-1" && reused == "token-1")
        let refreshed = try await store.token(using: session, now: Date(timeIntervalSince1970: 2800))
        #expect(refreshed == "token-2")
        store.clear()
        let cleared = try await store.token(using: session, now: Date(timeIntervalSince1970: 2801))
        #expect(cleared == "token-3")
    }

    @Test @MainActor func thirdProviderPersistsAndLegacyDefaultsStayDoubao() throws {
        let legacy = try JSONDecoder().decode(DictationPreferences.self, from: Data(#"{"maximumSeconds":60}"#.utf8))
        #expect(legacy.provider == .doubao)
        let settings = DictationPreferences(maximumSeconds: 60, provider: .doubaoIME)
        let decoded = try JSONDecoder().decode(DictationPreferences.self, from: JSONEncoder().encode(settings))
        #expect(decoded.provider == .doubaoIME)
        #expect(DictationProvider.doubaoIME.title == "豆包输入法")
        #expect(DictationProvider.doubaoIME.makeSession() is DoubaoIMEASRClient)
        #expect(DictationProvider.allCases == [.doubao, .doubaoIME, .wechat])
    }

    /// Opt-in native Swift end-to-end probe. Sends only the explicit synthetic WAV fixture.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_DOUBAO_IME_LIVE_TEST"] == "1"))
    @MainActor func nativeDoubaoIMELiveWithExplicitSyntheticAudio() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["UNTITLED_DOUBAO_IME_SYNTHETIC_WAV"])
        let url = URL(fileURLWithPath: path)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try #require(size > 44 && size < 1_100_000, "Only short, explicit synthetic WAV fixtures may be submitted.")
        let wav = try Data(contentsOf: url)
        try #require(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        try #require(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        var position = 12, pcm: Data?
        while position + 8 <= wav.count {
            let chunkSize = (0..<4).reduce(0) { $0 | Int(wav[position + 4 + $1]) << (8 * $1) }
            guard chunkSize >= 0, chunkSize <= wav.count - position - 8 else { break }
            if String(decoding: wav[position..<position + 4], as: UTF8.self) == "data" {
                pcm = wav.subdata(in: position + 8..<position + 8 + chunkSize)
                break
            }
            position += 8 + chunkSize + chunkSize % 2
        }
        let audio = try #require(pcm)
        #expect(audio.count > 32000 && audio.count < 1_000_000)
        let client = DoubaoIMEASRClient()
        defer { client.cancel() }
        var duringStream = 0, finalText = "", failure: Error?
        var streaming = true
        client.onTranscript = { text in
            if streaming && !text.isEmpty { duringStream += 1 }
            finalText = text
        }
        client.onFailure = { failure = $0 }
        try await client.start()
        let started = ContinuousClock.now
        for offset in stride(from: 0, to: audio.count, by: 3200) {
            try await client.send(audio.subdata(in: offset..<min(offset + 3200, audio.count)))
            let deadline = started.advanced(by: .milliseconds((min(offset + 3200, audio.count) * 1000) / 32000))
            try await ContinuousClock().sleep(until: deadline)
        }
        streaming = false
        let final = try await client.finish()
        #expect(failure == nil)
        #expect(duringStream > 1)
        #expect(!final.isEmpty && final == finalText)
        #expect(final.contains("测试") || final.contains("3"))
        print("Native Doubao IME verification: \(duringStream) nonempty streaming updates, \(final.utf16.count) final UTF-16 units; no microphone/AX used.")
    }

    private func append(_ number: Int, _ value: Data, to data: inout Data) {
        data.append(contentsOf: varint(UInt64(number << 3 | 2)))
        data.append(contentsOf: varint(UInt64(value.count)))
        data.append(value)
    }

    private func varint(_ value: UInt64) -> [UInt8] {
        var value = value, bytes: [UInt8] = []
        repeat {
            bytes.append(UInt8(value & 127) | (value > 127 ? 128 : 0))
            value >>= 7
        } while value != 0
        return bytes
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
