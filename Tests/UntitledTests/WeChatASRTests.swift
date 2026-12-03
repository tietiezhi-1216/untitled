import Foundation
import Testing
import UntitledPluginSDK
@testable import UntitledPluginSpeech

struct WeChatASRTests {
    @Test func secp128r1ECDHCommutesAndValidatesCurvePoints() throws {
        let alice = try WeChatSecp128r1.generateKeyPair()
        let bob = try WeChatSecp128r1.generateKeyPair()

        #expect(alice.publicKeyHex.count == 66)
        #expect(alice.publicKeyHex.hasPrefix("04"))
        #expect(bob.publicKeyHex.count == 66)
        #expect(bob.publicKeyHex.hasPrefix("04"))
        _ = try WeChatSecp128r1.parsePublicKey(alice.publicKeyHex)
        _ = try WeChatSecp128r1.parsePublicKey(bob.publicKeyHex)

        let sharedAB = try WeChatSecp128r1.sharedAESKey(privateKey: alice.privateKey, serverPublicKeyHex: bob.publicKeyHex)
        let sharedBA = try WeChatSecp128r1.sharedAESKey(privateKey: bob.privateKey, serverPublicKeyHex: alice.publicKeyHex)
        #expect(sharedAB == sharedBA)
        #expect(sharedAB.count == 32)
        #expect(sharedAB == sharedAB.uppercased())

        // Known off-curve point must be rejected.
        let invalidHex = "04" + String(repeating: "0", count: 31) + "1" + String(repeating: "0", count: 31) + "1"
        #expect(throws: PluginError.self) {
            _ = try WeChatSecp128r1.parsePublicKey(invalidHex)
        }
        #expect(throws: PluginError.self) {
            _ = try WeChatSecp128r1.parsePublicKey("02" + String(repeating: "A", count: 64))
        }
    }

    @Test func aesECBEncryptsAndUnpadsPKCS7AndISO7816() throws {
        let key = WeChatASRProtocol.channelKey
        for length in [0, 1, 15, 16, 17, 31, 64, 129] {
            let payload = Data((0..<length).map { UInt8($0 & 0xFF) })
            let ciphertext = try WeChatAES.encrypt(payload, key: key)
            #expect(ciphertext.count % 16 == 0)
            let decoded = try WeChatAES.decrypt(ciphertext, key: key)
            #expect(decoded == payload)
        }

        // ISO 7816-4 fallback unpadding (0x80 followed by zero bytes).
        var isoPadded = Data([0x12, 0x34, 0x56])
        isoPadded.append(0x80)
        isoPadded.append(contentsOf: repeatElement(UInt8(0x00), count: 12))
        #expect(try WeChatAES.unpad(isoPadded) == Data([0x12, 0x34, 0x56]))

        #expect(throws: PluginError.self) {
            _ = try WeChatAES.decrypt(Data([0x01, 0x02]), key: key)
        }
        #expect(throws: PluginError.self) {
            _ = try WeChatAES.unpad(Data(repeating: 0x00, count: 16))
        }
    }

    @Test func ephemeralDeviceCodeAndSignatureMatchGroundTruthFormat() throws {
        // Check known prefix hash reproduction without hardcoding any device identity in source logic.
        let derived = WeChatSigning.deviceCode(prefix: "gaugnfxyhrmxepxi")
        #expect(derived == "gaugnfxyhrmxepxi0FF64E7D80A3CB6960C9B59B07CA9A7E")

        let generated = try WeChatSigning.generateEphemeralDeviceCode()
        #expect(generated.count == 48)
        let prefix = String(generated.prefix(16))
        #expect(prefix.allSatisfy { ("a"..."z").contains($0) })
        #expect(generated == WeChatSigning.deviceCode(prefix: prefix))

        let sign = WeChatSigning.sign(
            osType: "1",
            version: "4.0.1.59407",
            scene: "2",
            cmdID: "4547",
            subCmdID: "0",
            timestamp: "1700000000000",
            bodyMD5: "D41D8CD98F00B204E9800998ECF8427E",
            identity: "8848070726464666",
            traceID: "abcdefghijklmnop",
            taskID: "2002",
            salt: "aI0wC6qT1nB3nN5r"
        )
        #expect(sign.count == 64)
        #expect(sign == sign.uppercased())
    }

    @Test func snappyRoundTripsAndRejectsDecompressionBombs() throws {
        let samples: [Data] = [
            Data(),
            Data("short".utf8),
            Data(repeating: 0xAB, count: 4096),
            Data((0..<1200).map { UInt8(($0 * 7) % 19) }),
            WeChatOpusEncoder.streamHeader + Data("周四开会。\n\n请带上报价单。".utf8)
                + Data(repeating: 0x42, count: 512)
        ]
        for sample in samples {
            let compressed = WeChatSnappy.compress(sample)
            let decompressed = try WeChatSnappy.decompress(compressed)
            #expect(decompressed == sample)
        }

        // Declared uncompressed length > maxOutputBytes must be rejected immediately.
        let bombHeader = WeChatProtobuf.encodeVarint(UInt64(DoubaoASRLimits.messageBytes + 1)) + Data([0x00, 0xAA])
        #expect(throws: PluginError.self) {
            _ = try WeChatSnappy.decompress(bombHeader)
        }
    }

    @Test func protobufAndNotifyPushParseMultiByteTagsAndPreserveParagraphs() throws {
        let voiceID = "12345612345678901234567890"
        var responsePB = Data()
        responsePB.append(WeChatProtobuf.encodeField(2, string: voiceID))
        responsePB.append(WeChatProtobuf.encodeField(3, varint: 9))
        responsePB.append(WeChatProtobuf.encodeField(4, string: "周四开会请带上报价单"))
        responsePB.append(WeChatProtobuf.encodeField(5, varint: 1))
        responsePB.append(WeChatProtobuf.encodeField(6, varint: 120))
        responsePB.append(WeChatProtobuf.encodeField(7, varint: 4096))
        responsePB.append(WeChatProtobuf.encodeField(13, string: "周四开会，请带上报价单。"))
        responsePB.append(WeChatProtobuf.encodeField(14, varint: 3))
        responsePB.append(WeChatProtobuf.encodeField(15, string: "周四开会。\n\n请带上报价单。"))
        responsePB.append(WeChatProtobuf.encodeField(17, varint: 1))
        responsePB.append(WeChatProtobuf.encodeField(18, varint: 1))
        responsePB.append(WeChatProtobuf.encodeField(19, varint: 1))

        let compressedResponse = WeChatSnappy.compress(WeChatProtobuf.encodeField(1, bytes: responsePB))
        var pushInfo = Data()
        pushInfo.append(WeChatProtobuf.encodeField(1, varint: 13))
        pushInfo.append(WeChatProtobuf.encodeField(4, bytes: compressedResponse))

        let key = "0123456789ABCDEF0123456789ABCDEF"
        let encryptedPush = try WeChatAES.encrypt(pushInfo, key: key)
        let notifyBody = WeChatProtobuf.encodeField(5, bytes: encryptedPush)
        var outer = Data()
        outer.append(WeChatProtobuf.encodeField(3, string: "notify"))
        outer.append(WeChatProtobuf.encodeField(4, bytes: notifyBody))

        let parsed = try #require(try WeChatASRProtocol.parseNotifyPush(outer, aesKeys: ["FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF", key]))
        #expect(parsed.voiceID == voiceID)
        #expect(parsed.seq == 9)
        #expect(parsed.endReqSeq == 3)
        #expect(parsed.intervalMs == 120)
        #expect(parsed.maxPacketSize == 4096)
        #expect(parsed.asrProgress == 1)
        #expect(parsed.basicPolishProgress == 1)
        #expect(parsed.aggressivePolishProgress == 1)
        #expect(parsed.aggressivePolishedText == "周四开会。\n\n请带上报价单。")

        let oversizedText = String(repeating: "😀", count: DoubaoASRLimits.textLength / 2 + 1)
        let badResp = WeChatProtobuf.encodeField(2, string: voiceID) + WeChatProtobuf.encodeField(4, string: oversizedText)
        #expect(throws: PluginError.self) {
            _ = try WeChatASRProtocol.parseRecognizeResponse(badResp)
        }
    }

    @Test func transcriptStateTracksStreamingDraftsAndPolishBarrier() throws {
        let voiceID = "12345612345678901234567890"
        var state = WeChatTranscriptState()

        let draft1 = WeChatRecognizeResponse(
            voiceID: voiceID, seq: 2, rawText: "周四开会", polishedText: "", aggressivePolishedText: "",
            endFlag: nil, intervalMs: 80, maxPacketSize: 3200, endReqSeq: 1,
            asrProgress: 2, basicPolishProgress: 2, aggressivePolishProgress: 2
        )
        #expect(try state.accept(draft1, voiceID: voiceID))
        #expect(state.currentText == "周四开会")
        #expect(state.packetLimit == 3200)
        #expect(state.packetIntervalMs == 80)

        // Older out-of-order response must be ignored.
        let stale = WeChatRecognizeResponse(
            voiceID: voiceID, seq: 1, rawText: "周", polishedText: "", aggressivePolishedText: "",
            endFlag: nil, intervalMs: nil, maxPacketSize: nil, endReqSeq: 1,
            asrProgress: nil, basicPolishProgress: nil, aggressivePolishProgress: nil
        )
        #expect(try state.accept(stale, voiceID: voiceID) == false)
        #expect(state.currentText == "周四开会")

        // Mark end sent on packet 2; basic polish done while aggressive still pending (progress == 2).
        state.markEndSent(sequence: 2)
        let basicDone = WeChatRecognizeResponse(
            voiceID: voiceID, seq: 3, rawText: "周四开会请带上报价单",
            polishedText: "周四开会，请带上报价单。", aggressivePolishedText: "",
            endFlag: 1, intervalMs: nil, maxPacketSize: nil, endReqSeq: 2,
            asrProgress: 1, basicPolishProgress: 1, aggressivePolishProgress: 2
        )
        #expect(try state.accept(basicDone, voiceID: voiceID))
        #expect(state.currentText == "周四开会，请带上报价单。")
        #expect(!state.isTerminal)
        #expect(throws: PluginError.self) {
            _ = try state.finalText(afterFinish: true, hadAudio: true)
        }

        let aggressiveDone = WeChatRecognizeResponse(
            voiceID: voiceID, seq: 4, rawText: "周四开会请带上报价单",
            polishedText: "周四开会，请带上报价单。", aggressivePolishedText: "周四开会。\n\n请带上报价单。",
            endFlag: 1, intervalMs: nil, maxPacketSize: nil, endReqSeq: 2,
            asrProgress: 1, basicPolishProgress: 1, aggressivePolishProgress: 1
        )
        #expect(try state.accept(aggressiveDone, voiceID: voiceID))
        #expect(state.isTerminal)
        #expect(throws: PluginError.self) {
            _ = try state.finalText(afterFinish: false, hadAudio: true)
        }
        #expect(try state.finalText(afterFinish: true, hadAudio: true) == "周四开会。\n\n请带上报价单。")
    }

    @Test func transcriptStateFinalBarrierAndEmptyAudio() throws {
        let voiceID = "12345612345678901234567890"
        var state = WeChatTranscriptState()
        state.markEndSent(sequence: 2)
        let final = WeChatRecognizeResponse(
            voiceID: voiceID, seq: 4, rawText: "原始文本",
            polishedText: "基础润色。", aggressivePolishedText: "周四开会。\n\n请带上报价单。",
            endFlag: 1, intervalMs: nil, maxPacketSize: nil, endReqSeq: 2,
            asrProgress: 1, basicPolishProgress: 1, aggressivePolishProgress: 1
        )
        _ = try state.accept(final, voiceID: voiceID)
        #expect(throws: PluginError.self) { _ = try state.finalText(afterFinish: false, hadAudio: true) }
        #expect(try state.finalText(afterFinish: true, hadAudio: true) == "周四开会。\n\n请带上报价单。")

        let emptyState = WeChatTranscriptState()
        #expect(try emptyState.finalText(afterFinish: true, hadAudio: false).isEmpty)
        #expect(throws: PluginError.self) { _ = try emptyState.finalText(afterFinish: false, hadAudio: false) }
    }

    @Test func opusEncoderProducesOpusRawV1Frames() throws {
        let encoder = try WeChatOpusEncoder()
        defer { encoder.close() }

        #expect(WeChatOpusEncoder.streamHeader.count == 16)
        #expect(WeChatOpusEncoder.streamHeader.starts(with: Data("#!OPUS_RAW_V1".utf8)))

        // 2.5 frames (1600 bytes) of 440 Hz 16 kHz mono Int16 sine wave.
        var pcm = Data(capacity: 1600)
        for sampleIndex in 0..<800 {
            let sample = Int16(sin(Double(sampleIndex) * 2.0 * .pi * 440.0 / 16_000.0) * 12_000.0)
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }

        let frames = try encoder.encode(pcm)
        #expect(frames.count == 2)
        let tail = try encoder.finish()
        #expect(tail.count == 1)

        for frame in frames + tail {
            #expect(frame.count > 3)
            let len = Int(frame[0]) | (Int(frame[1]) << 8)
            #expect(len == frame.count - 2)
            #expect(frame[2] == 0xB8)
        }
    }

    @Test @MainActor func sessionCacheRespectsTTLAndClear() {
        let cache = WeChatASRSessionCache()
        let base = ContinuousClock.now
        let creds = WeChatBootstrapCredentials(
            uin: 8848070726464666,
            scene1AESKey: String(repeating: "A", count: 32),
            scene2AESKey: String(repeating: "B", count: 32),
            clockSkewMs: 0,
            createdAt: base
        )
        cache.store(creds)
        #expect(cache.takeIfValid(now: base + .seconds(60))?.uin == creds.uin)
        #expect(cache.takeIfValid(now: base + .seconds(60)) == nil)

        cache.store(creds)
        #expect(cache.takeIfValid(now: base + .seconds(301)) == nil)

        cache.store(creds)
        cache.clear()
        #expect(cache.takeIfValid(now: base + .seconds(1)) == nil)
    }

    // Opt in with a synthetic mono 16 kHz signed little-endian PCM file (no FreeASR needed).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_PCM"] != nil), .timeLimit(.minutes(3)))
    @MainActor func nativeWeChatStreamsAndReturnsPolishedText() async throws {
        WeChatASRSessionCache.shared.clear()
        let path = try #require(ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_PCM"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let clock = ContinuousClock()

        func runOnce(label: String) async throws -> String {
            let client = WeChatASRClient()
            defer { client.cancel() }
            let started = clock.now
            var firstDraft: Duration?
            var updates = 0
            client.onTranscript = { text in
                if !text.isEmpty {
                    if firstDraft == nil { firstDraft = started.duration(to: clock.now) }
                    updates += 1
                }
            }
            try await client.start()
            let connectDuration = started.duration(to: clock.now)
            var nextSend = clock.now
            for offset in stride(from: 0, to: data.count, by: 3200) {
                let end = min(offset + 3200, data.count)
                try await client.send(data.subdata(in: offset..<end))
                nextSend += .milliseconds(100)
                try await clock.sleep(until: nextSend)
            }
            let liveUpdates = updates
            let stopped = clock.now
            let final = try await client.finish()
            let latency = stopped.duration(to: clock.now)
            print("WeChat native live test (\(label)): connect=\(connectDuration), updates before stop=\(liveUpdates), first draft=\(String(describing: firstDraft)), stop to final=\(latency), finalUTF16=\(final.utf16.count)")
            #expect(liveUpdates > 0)
            #expect(!final.isEmpty)
            return final
        }

        let coldFinal = try await runOnce(label: "cold")
        for term in (ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_TERMS"] ?? "").split(separator: "|") {
            #expect(coldFinal.contains(term))
        }
        let warmFinal = try await runOnce(label: "warm")
        #expect(!warmFinal.isEmpty)
    }
}
