import Foundation
import os
import Testing
import UntitledCore
@testable import UntitledFeatureSpeech

@Suite(.serialized) struct WeChatASRTests {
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
        let draftRevision = state.recognitionRevision
        #expect(try !state.accept(draft1, voiceID: voiceID))
        #expect(state.recognitionRevision == draftRevision)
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
        #expect(WeChatASRProtocol.sessionCacheTTLSeconds == 900.0)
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
        #expect(cache.takeIfValid(now: base + .seconds(899))?.uin == creds.uin)

        cache.store(creds)
        #expect(cache.takeIfValid(now: base + .seconds(901)) == nil)

        cache.store(creds)
        cache.clear()
        #expect(cache.takeIfValid(now: base + .seconds(1)) == nil)
    }

    @Test @MainActor func optionAReusesTransportAndPreservesCredentialsAcrossFinishAndCancel() async throws {
        let server = FakeWeChatServer()
        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            openNotifyTimeout: .seconds(2),
            pingTimeout: .seconds(1),
            reconnectGraceDelay: .milliseconds(5)
        )
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }

        let pcm = syntheticTonePCM(milliseconds: 120)

        // 1. Cold start: 1 transport, 1 bootstrap (5 HTTP calls), 1 WS open, completes cleanly.
        do {
            let client = WeChatASRClient(pool: pool)
            var drafts: [String] = []
            client.onTranscript = { drafts.append($0) }
            try await client.start()
            try await client.send(pcm)
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
            #expect(!drafts.isEmpty)
        }
        let afterCold = await server.snapshot()
        #expect(afterCold.transportsCreated == 1)
        #expect(afterCold.transportsInvalidated == 0)
        #expect(afterCold.genUinCalls == 1)
        #expect(afterCold.wsOpens == 1)
        #expect(afterCold.wsCloses == 1)
        #expect(await pool.hasValidCredentials())
        #expect(await pool.hasActiveTransport())

        // 2. Warm start + user cancels mid-utterance: reuses transport & credentials, and cancel keeps credentials!
        do {
            let client = WeChatASRClient(pool: pool)
            try await client.start()
            client.cancel()
            try await waitUntil { await server.snapshot().wsCloses == 2 }
        }
        let afterCancel = await server.snapshot()
        #expect(afterCancel.transportsCreated == 1)
        #expect(afterCancel.genUinCalls == 1)
        #expect(afterCancel.wsOpens == 2)
        #expect(await pool.hasValidCredentials())

        // 3. Warm start after cancel: still 0 new bootstraps, completes cleanly.
        do {
            let client = WeChatASRClient(pool: pool)
            try await client.start()
            try await client.send(pcm)
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
        }
        let afterWarm = await server.snapshot()
        #expect(afterWarm.transportsCreated == 1)
        #expect(afterWarm.genUinCalls == 1)
        #expect(afterWarm.wsOpens == 3)

        // 4. Server rejects next openNotify once -> transparent fallback re-bootstrap once and succeeds.
        await server.rejectNextOpenNotify(count: 1)
        do {
            let client = WeChatASRClient(pool: pool)
            try await client.start()
            try await client.send(pcm)
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
        }
        let afterFallback = await server.snapshot()
        #expect(afterFallback.genUinCalls == 2)

        await pool.teardown(clearCredentials: true, disableFastWake: true)
        try await waitUntil { await server.snapshot().transportsInvalidated == 1 }
        let afterTeardown = await server.snapshot()
        #expect(afterTeardown.transportsInvalidated == 1)
        #expect(await !pool.hasValidCredentials())
        #expect(await !pool.hasActiveTransport())
    }

    @Test @MainActor func finalizationWaitsPastItsFirstDeadlineWhileWeChatKeepsRevising() async throws {
        let server = FakeWeChatServer(finalAfterPolls: 9)
        let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
        let client = WeChatASRClient(pool: pool, finalizationIdleTimeout: .milliseconds(650))
        defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        try await client.start()
        try await client.send(syntheticTonePCM(milliseconds: 120))
        let final = try await client.finish()
        #expect(final == "周四开会。\n\n请带上报价单。")
        try await waitUntil { await server.snapshot().wsCloses == 1 }
    }

    @Test @MainActor func optionCFastWakePreWarmsProvidesZeroRTTConnectAndRearmsAfterUtterance() async throws {
        let server = FakeWeChatServer()
        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            pingInterval: .seconds(30),
            maxSocketAge: .seconds(600),
            openNotifyTimeout: .seconds(2),
            pingTimeout: .seconds(1),
            reconnectGraceDelay: .milliseconds(5)
        )
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }

        await pool.setFastWakeEnabled(true)
        try await waitUntil { await pool.currentStatus() == .ready }
        #expect(await pool.hasAliveStandbyChannel())

        let preDictation = await server.snapshot()
        #expect(preDictation.transportsCreated == 1)
        #expect(preDictation.genUinCalls == 1)
        #expect(preDictation.wsOpens == 1)
        let httpBeforeStart = preDictation.httpRequests

        // Dictation #1: 0 new HTTP requests and 0 new WS opens during start()!
        let pcm = syntheticTonePCM(milliseconds: 120)
        do {
            let client = WeChatASRClient(pool: pool)
            try await client.start()
            let rightAfterStart = await server.snapshot()
            #expect(rightAfterStart.httpRequests == httpBeforeStart)
            #expect(rightAfterStart.wsOpens == preDictation.wsOpens)
            #expect(rightAfterStart.genUinCalls == 1)

            try await client.send(pcm)
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
        }

        // Pool automatically re-arms a fresh standby WS using the cached credentials (0 extra bootstraps!).
        try await waitUntil {
            let status = await pool.currentStatus()
            let opens = await server.snapshot().wsOpens
            return status == .ready && opens == 2
        }
        let afterRearm = await server.snapshot()
        #expect(afterRearm.genUinCalls == 1)
        #expect(afterRearm.transportsCreated == 1)
        #expect(await pool.hasAliveStandbyChannel())

        // Dictation #2: again 0-RTT connect!
        let httpBeforeSecond = afterRearm.httpRequests
        do {
            let client = WeChatASRClient(pool: pool)
            try await client.start()
            let rightAfterStart2 = await server.snapshot()
            #expect(rightAfterStart2.httpRequests == httpBeforeSecond)
            #expect(rightAfterStart2.wsOpens == 2)
            client.cancel()
        }

        // Even after cancel, pool re-arms smoothly without re-bootstrapping!
        try await waitUntil {
            let status = await pool.currentStatus()
            let opens = await server.snapshot().wsOpens
            return status == .ready && opens == 3
        }
        #expect(await server.snapshot().genUinCalls == 1)
    }

    @Test @MainActor func fastWakeRecoversTransparentlyFromDeadAndHalfOpenStandbySockets() async throws {
        let server = FakeWeChatServer()
        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            pingInterval: .seconds(30),
            rapidDisconnectThreshold: .seconds(60),
            backoffSchedule: [.seconds(60)],
            openNotifyTimeout: .seconds(2),
            pingTimeout: .seconds(1),
            reconnectGraceDelay: .seconds(60)
        )
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }

        await pool.setFastWakeEnabled(true)
        try await waitUntil { await pool.currentStatus() == .ready }

        // Part A: Standby socket drops silently before dictation starts -> falls back cleanly to warm credentials.
        await server.forceCloseLatestSocket()
        try await waitUntil { await !pool.hasAliveStandbyChannel() }

        let pcm = syntheticTonePCM(milliseconds: 120)
        do {
            let client = WeChatASRClient(pool: pool)
            try await client.start()
            try await client.send(pcm)
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
        }
        #expect(await server.snapshot().genUinCalls == 1)

        // Part B: Re-arm fresh pool, start dictation on standby channel, then drop that channel mid-session!
        await pool.teardown(clearCredentials: true, disableFastWake: true)
        let server2 = FakeWeChatServer()
        let pool2 = WeChatASRStandbyPool(
            makeTransport: { server2.makeTransport() },
            pingInterval: .seconds(30),
            openNotifyTimeout: .seconds(2),
            pingTimeout: .seconds(1),
            reconnectGraceDelay: .milliseconds(5)
        )
        defer { Task { await pool2.teardown(clearCredentials: true, disableFastWake: true) } }

        await pool2.setFastWakeEnabled(true)
        try await waitUntil { await pool2.currentStatus() == .ready }
        #expect(await server2.snapshot().wsOpens == 1)

        var failures: [Error] = []
        let client2 = WeChatASRClient(pool: pool2)
        client2.onFailure = { failures.append($0) }
        try await client2.start()
        // Simulate half-open standby channel failing right after checkout.
        await server2.forceCloseLatestSocket()
        try await waitUntil { await server2.snapshot().wsOpens == 2 }
        #expect(failures.isEmpty)

        try await client2.send(pcm)
        let final2 = try await client2.finish()
        #expect(final2 == "周四开会。\n\n请带上报价单。")
        #expect(failures.isEmpty)
    }

    @Test @MainActor func fastWakeCoalescesInFlightWarmAndSupportsCancellableCheckout() async throws {
        let server = FakeWeChatServer()
        await server.pauseNextGenUin()
        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            pingInterval: .seconds(30),
            openNotifyTimeout: .seconds(2),
            pingTimeout: .seconds(1),
            reconnectGraceDelay: .milliseconds(5)
        )
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }

        await pool.setFastWakeEnabled(true)
        try await waitUntil { await server.isPausedAtGenUin() }

        // Start a dictation while warmTask is in flight; cancelling it must abort promptly without deadlock.
        let cancelledClient = WeChatASRClient(pool: pool)
        let cancelledTask = Task { try await cancelledClient.start() }
        try await Task.sleep(for: .milliseconds(25))
        cancelledTask.cancel()
        cancelledClient.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelledTask.value
        }

        // Start a real dictation joining the SAME in-flight warmTask -> release gate -> only 1 bootstrap total!
        let client = WeChatASRClient(pool: pool)
        let startTask = Task { try await client.start() }
        try await Task.sleep(for: .milliseconds(25))
        await server.resumePausedGenUin()
        try await startTask.value

        let snap = await server.snapshot()
        #expect(snap.genUinCalls == 1)
        #expect(snap.wsOpens == 1)
        client.cancel()
    }

    @Test @MainActor func fastWakeBacksOffOnFailuresAndTearsDownCleanlyAcrossSleepOfflineAndMultiRoundDisable() async throws {
        let server = FakeWeChatServer()
        await server.failNextTimestamps(count: 2)
        let sleeps = SleepRecorder()

        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            sleep: { duration in
                await sleeps.record(duration)
                try await Task.sleep(for: .milliseconds(10))
            },
            pingInterval: .seconds(45),
            backoffSchedule: [.seconds(5), .seconds(15), .seconds(30)],
            openNotifyTimeout: .seconds(2),
            pingTimeout: .seconds(1),
            reconnectGraceDelay: .milliseconds(5)
        )

        await pool.setFastWakeEnabled(true)
        try await waitUntil { await pool.currentStatus() == .ready }
        let recordedSleeps = await sleeps.all()
        #expect(recordedSleeps.prefix(2) == [.seconds(5), .seconds(15)])

        // Multi-round sleep / wake / offline / online / disable lifecycle (10 rounds).
        for _ in 0..<10 {
            await pool.setSystemSleeping(true)
            #expect(await !pool.hasAliveStandbyChannel())
            #expect(await !pool.hasActiveTransport())
            #expect(await pool.currentStatus() == .waitingRetry)

            await pool.setSystemSleeping(false)
            try await waitUntil { await pool.currentStatus() == .ready }

            await pool.setNetworkAvailable(false, pathChanged: false)
            #expect(await !pool.hasAliveStandbyChannel())
            #expect(await !pool.hasActiveTransport())
            #expect(await pool.currentStatus() == .waitingRetry)

            await pool.setNetworkAvailable(true, pathChanged: true)
            try await waitUntil { await pool.currentStatus() == .ready }

            await pool.setFastWakeEnabled(false)
            #expect(await pool.currentStatus() == .off)
            #expect(await !pool.hasAliveStandbyChannel())
            #expect(await !pool.hasActiveTransport())

            await pool.setFastWakeEnabled(true)
            try await waitUntil { await pool.currentStatus() == .ready }
        }

        await pool.teardown(clearCredentials: true, disableFastWake: true)
        try await waitUntil {
            let s = await server.snapshot()
            return s.wsOpens == s.wsCloses && s.transportsCreated == s.transportsInvalidated
        }
        let finalSnap = await server.snapshot()
        #expect(finalSnap.wsOpens == finalSnap.wsCloses)
        #expect(finalSnap.transportsCreated == finalSnap.transportsInvalidated)
        #expect(await !pool.hasValidCredentials())

        // Weak-reference release check (no retain cycles across coordinator + pool + client).
        weak var weakPool: WeChatASRStandbyPool?
        weak var weakCoordinator: WeChatASRStandbyCoordinator?
        weak var weakClient: WeChatASRClient?
        do {
            let localServer = FakeWeChatServer()
            let localPool = WeChatASRStandbyPool(
                makeTransport: { localServer.makeTransport() },
                pingInterval: .seconds(30),
                reconnectGraceDelay: .milliseconds(5)
            )
            let localCoordinator = WeChatASRStandbyCoordinator(pool: localPool, usesSystemMonitors: false)
            let localClient = WeChatASRClient(pool: localPool)
            weakPool = localPool
            weakCoordinator = localCoordinator
            weakClient = localClient
            localCoordinator.update(enabled: true)
            try await waitUntil { await localPool.currentStatus() == .ready }
            await localCoordinator.teardownAndWait(clearCredentials: true)
            localClient.cancel()
        }
        try await waitUntil { weakPool == nil && weakCoordinator == nil && weakClient == nil }
    }

    private final class StubURLProtocolClientState: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        private var mode: Mode = .response(status: 200, body: Data())

        enum Mode {
            case response(status: Int, body: Data)
            case urlError(URLError.Code)
        }

        func reset(mode: Mode) {
            lock.lock()
            self.mode = mode
            requests = []
            lock.unlock()
        }

        func record(_ request: URLRequest) -> Mode {
            lock.lock()
            defer { lock.unlock() }
            requests.append(request)
            return mode
        }

        var requestCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return requests.count
        }
    }

    private class StubURLProtocol: URLProtocol {
        class var stubState: StubURLProtocolClientState { fatalError("abstract") }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let mode = type(of: self).stubState.record(request)
            switch mode {
            case .response(let status, let body):
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            case .urlError(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            }
        }

        override func stopLoading() {}
    }

    private final class DirectStubURLProtocol: StubURLProtocol {
        static let state = StubURLProtocolClientState()
        override class var stubState: StubURLProtocolClientState { state }
    }

    private final class ProxyStubURLProtocol: StubURLProtocol {
        static let state = StubURLProtocolClientState()
        override class var stubState: StubURLProtocolClientState { state }
    }

    @Test func transportConfigurationsBypassSystemProxyForDirectRoute() {
        let bypass = URLSessionWeChatTransport.makeConfiguration(bypassSystemProxy: true)
        #expect(bypass.connectionProxyDictionary?.isEmpty == true)
        #expect(bypass.httpShouldSetCookies == false && bypass.urlCache == nil)
        let system = URLSessionWeChatTransport.makeConfiguration(bypassSystemProxy: false)
        #expect(system.connectionProxyDictionary == nil)
    }

    @Test @MainActor func transportFallsBackToSystemProxyOnceOnTransportFailure() async throws {
        DirectStubURLProtocol.state.reset(mode: .urlError(.networkConnectionLost))
        ProxyStubURLProtocol.state.reset(mode: .response(status: 200, body: Data("proxy-ok".utf8)))

        let directConfig = URLSessionConfiguration.ephemeral
        directConfig.protocolClasses = [DirectStubURLProtocol.self]
        let proxyConfig = URLSessionConfiguration.ephemeral
        proxyConfig.protocolClasses = [ProxyStubURLProtocol.self]
        let directSession = URLSession(configuration: directConfig)
        let proxySession = URLSession(configuration: proxyConfig)
        defer {
            directSession.invalidateAndCancel()
            proxySession.invalidateAndCancel()
        }

        let transport = URLSessionWeChatTransport(directSession: directSession, proxySession: proxySession)
        let request = URLRequest(url: URL(string: "https://wetype.weixin.qq.com/api_v2")!)
        let (data, status) = try await transport.performHTTP(request)
        #expect(status == 200 && data == Data("proxy-ok".utf8))
        #expect(transport.isUsingSystemProxyFallback)
        #expect(DirectStubURLProtocol.state.requestCount == 1)
        #expect(ProxyStubURLProtocol.state.requestCount == 1)

        // Subsequent requests stay on the selected proxy route without touching direct again.
        _ = try await transport.performHTTP(request)
        #expect(DirectStubURLProtocol.state.requestCount == 1)
        #expect(ProxyStubURLProtocol.state.requestCount == 2)
    }

    @Test @MainActor func transportDoesNotFallbackForCancellationOrAlreadySelectedRoute() async throws {
        DirectStubURLProtocol.state.reset(mode: .urlError(.cancelled))
        ProxyStubURLProtocol.state.reset(mode: .response(status: 200, body: Data()))
        let directConfig = URLSessionConfiguration.ephemeral
        directConfig.protocolClasses = [DirectStubURLProtocol.self]
        let proxyConfig = URLSessionConfiguration.ephemeral
        proxyConfig.protocolClasses = [ProxyStubURLProtocol.self]
        let directSession = URLSession(configuration: directConfig)
        let proxySession = URLSession(configuration: proxyConfig)
        defer {
            directSession.invalidateAndCancel()
            proxySession.invalidateAndCancel()
        }

        let transport = URLSessionWeChatTransport(directSession: directSession, proxySession: proxySession)
        let request = URLRequest(url: URL(string: "https://wetype.weixin.qq.com/api_v2")!)
        await #expect(throws: URLError.self) { _ = try await transport.performHTTP(request) }
        #expect(!transport.isUsingSystemProxyFallback)
        #expect(DirectStubURLProtocol.state.requestCount == 1)
        #expect(ProxyStubURLProtocol.state.requestCount == 0)

        // Once switched, a proxy failure is surfaced as-is rather than retried direct.
        proxySession.invalidateAndCancel()
        DirectStubURLProtocol.state.reset(mode: .response(status: 200, body: Data()))
        let proxyConfig2 = URLSessionConfiguration.ephemeral
        proxyConfig2.protocolClasses = [ProxyStubURLProtocol.self]
        let proxySession2 = URLSession(configuration: proxyConfig2)
        defer { proxySession2.invalidateAndCancel() }
        let switched = URLSessionWeChatTransport(directSession: directSession, proxySession: proxySession2)
        #expect(switched.activateSystemProxyFallback())
        #expect(!switched.activateSystemProxyFallback())
        ProxyStubURLProtocol.state.reset(mode: .urlError(.cannotConnectToHost))
        await #expect(throws: URLError.self) { _ = try await switched.performHTTP(request) }
        #expect(DirectStubURLProtocol.state.requestCount == 0)
        #expect(ProxyStubURLProtocol.state.requestCount == 1)
    }

    @Test @MainActor func openNotifyRetriesOnceThroughProxyOnlyForTransportFailures() async throws {
        let credentials = WeChatBootstrapCredentials(
            uin: 8848070726464666,
            scene1AESKey: String(repeating: "A", count: 32),
            scene2AESKey: String(repeating: "B", count: 32),
            clockSkewMs: 0
        )
        let pool = WeChatASRStandbyPool(
            makeTransport: { fatalError("transport should not be created") },
            openNotifyTimeout: .seconds(1)
        )

        // Direct transport failure retries once through the proxy route and succeeds.
        do {
            let server = FakeWeChatServer()
            await server.failNextOpenSockets(count: 1, failure: .network)
            let transport = FakeWeChatTransport(id: UUID(), server: server)
            let channel = try await pool.openNotifyChannel(credentials: credentials, using: transport)
            #expect(await server.snapshot().openSocketAttempts == [false, true])
            #expect(transport.activations == 1 && transport.isUsingSystemProxyFallback)
            await channel.close()
        }

        // Plugin and cancellation errors are never retried.
        for failure in [FakeWeChatServer.SocketFailure.plugin, .cancellation] {
            let server = FakeWeChatServer()
            await server.failNextOpenSockets(count: 1, failure: failure)
            let transport = FakeWeChatTransport(id: UUID(), server: server)
            await #expect(throws: Error.self) {
                _ = try await pool.openNotifyChannel(credentials: credentials, using: transport)
            }
            #expect(await server.snapshot().openSocketAttempts == [false])
            #expect(transport.activations == 0 && !transport.isUsingSystemProxyFallback)
        }

        // A transport already on the proxy route fails once without switching again.
        do {
            let server = FakeWeChatServer()
            let transport = FakeWeChatTransport(id: UUID(), server: server)
            #expect(transport.activateSystemProxyFallback())
            await server.failNextOpenSockets(count: 1, failure: .network)
            await #expect(throws: URLError.self) {
                _ = try await pool.openNotifyChannel(credentials: credentials, using: transport)
            }
            #expect(await server.snapshot().openSocketAttempts == [true])
            #expect(transport.activations == 1)
        }
    }

    @Test @MainActor func freshSessionUploadsBufferedAudioDuringOpenNotifyHandshake() async throws {
        let server = FakeWeChatServer()
        await server.setOpenNotifyAckDelay(.milliseconds(350))
        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            openNotifyTimeout: .seconds(2)
        )
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        let client = WeChatASRClient(pool: pool)
        defer { client.cancel() }

        let startCompleted = OSAllocatedUnfairLock(initialState: false)
        let startTask = Task { @MainActor in
            try await client.start()
            startCompleted.withLock { $0 = true }
        }
        let pcm = syntheticTonePCM(milliseconds: 240)
        for offset in stride(from: 0, to: pcm.count, by: 3200) {
            try await client.send(pcm.subdata(in: offset..<min(offset + 3200, pcm.count)))
        }
        try await waitUntil { await !server.snapshot().uploadAttempts.isEmpty }
        #expect(!startCompleted.withLock { $0 })
        try await startTask.value
        let final = try await client.finish()
        #expect(final == "周四开会。\n\n请带上报价单。")
    }

    @Test @MainActor func freshSessionUploadFailureDuringHandshakeSurfacesError() async throws {
        let server = FakeWeChatServer()
        await server.setOpenNotifyAckDelay(.milliseconds(250))
        await server.setFailNextUploadURLErrors(WeChatASRProtocol.uploadMaxAttempts)
        let pool = WeChatASRStandbyPool(
            makeTransport: { server.makeTransport() },
            openNotifyTimeout: .seconds(2)
        )
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        let client = WeChatASRClient(pool: pool)
        defer { client.cancel() }

        let startTask = Task { @MainActor in try await client.start() }
        try await client.send(syntheticTonePCM(milliseconds: 120))
        let outcome = await startTask.result
        if case .success = outcome {
            // A very fast upload could fail after start returns; the failure must still surface.
            await #expect(throws: PluginError.self) { _ = try await client.finish() }
        } else if case .failure(let error) = outcome {
            #expect(error is PluginError)
        }
    }

    @Test @MainActor func concurrentUploadWindowIsBoundedAndEndWaitsForDrain() async throws {
        let server = FakeWeChatServer()
        await server.setResponseIntervalMs(30)
        await server.setUploadResponseDelay(.milliseconds(180))
        let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
        let client = WeChatASRClient(pool: pool)
        defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        try await client.start()
        let pcm = syntheticTonePCM(milliseconds: 600)
        for offset in stride(from: 0, to: pcm.count, by: 1600) {
            try await client.send(pcm.subdata(in: offset..<min(1600 + offset, pcm.count)))
            try await Task.sleep(for: .milliseconds(25))
        }
        let final = try await client.finish()
        #expect(final == "周四开会。\n\n请带上报价单。")
        let snapshot = await server.snapshot()
        #expect(snapshot.maxActiveUploads >= WeChatASRProtocol.minConcurrentUploads)
        #expect(snapshot.maxActiveUploads <= WeChatASRProtocol.maxConcurrentUploads)
        #expect(snapshot.isEndStartedWhileUploadActive == 0)
        let endUploads = snapshot.uploadAttempts.filter { $0.isEnd && $0.sequence > 0 }
        #expect(endUploads.count == 1)
        let firstEndIndex = snapshot.uploadAttempts.firstIndex { $0.isEnd && $0.sequence > 0 }
        let priorNonEnd = snapshot.uploadAttempts.prefix { !($0.isEnd && $0.sequence > 0) }
        #expect(firstEndIndex == priorNonEnd.count)
    }

    @Test @MainActor func outOfOrderUploadResponsesNeverRegressStreamingDrafts() async throws {
        let server = FakeWeChatServer()
        await server.setResponseIntervalMs(40)
        await server.setDistinctDraftsBySequence(true)
        await server.setUploadResponseDelay(.milliseconds(60))
        await server.holdUpload(sequence: 2)
        let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
        let client = WeChatASRClient(pool: pool)
        defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        var drafts: [String] = []
        client.onTranscript = { drafts.append($0) }
        try await client.start()
        let pcm = syntheticTonePCM(milliseconds: 80)
        var deliveredLaterDraft = false
        for _ in 0..<20 {
            try await client.send(pcm)
            try await Task.sleep(for: .milliseconds(60))
            if drafts.contains("草稿3") {
                deliveredLaterDraft = true
                break
            }
        }
        #expect(deliveredLaterDraft)
        await server.releaseUpload(sequence: 2)
        try await Task.sleep(for: .milliseconds(200))
        #expect(drafts.contains("草稿3"))
        #expect(!drafts.contains("草稿2"))
        let final = try await client.finish()
        #expect(final == "周四开会。\n\n请带上报价单。")
    }

    @Test @MainActor func uploadRetriesReuseTaskIDAndExhaustAfterThreeAttempts() async throws {
        // Two transient failures then success: same request/taskID retried with backoff.
        do {
            let server = FakeWeChatServer()
            await server.setFailNextUploadURLErrors(2)
            let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
            let client = WeChatASRClient(pool: pool)
            defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
            try await client.start()
            try await client.send(syntheticTonePCM(milliseconds: 120))
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
            let attempts = await server.snapshot().uploadAttempts.filter { !$0.isEnd && $0.sequence == 1 }
            #expect(attempts.count == 3)
            #expect(Set(attempts.map(\.taskID)).count == 1)
            if attempts.count == 3 {
                #expect(attempts[1].timestamp - attempts[0].timestamp >= 0.07)
                #expect(attempts[2].timestamp - attempts[1].timestamp >= 0.14)
            }
        }

        // Three consecutive transient failures surface a network error and stop retrying.
        do {
            let server = FakeWeChatServer()
            await server.setFailNextUploadURLErrors(WeChatASRProtocol.uploadMaxAttempts)
            let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
            let client = WeChatASRClient(pool: pool)
            defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
            try await client.start()
            try await client.send(syntheticTonePCM(milliseconds: 120))
            await #expect(throws: PluginError.self) { _ = try await client.finish() }
            let attempts = await server.snapshot().uploadAttempts.filter { !$0.isEnd && $0.sequence == 1 }
            #expect(attempts.count == WeChatASRProtocol.uploadMaxAttempts)
            #expect(Set(attempts.map(\.taskID)).count == 1)
        }

        // Cancellation is never retried.
        do {
            let server = FakeWeChatServer()
            await server.setUploadFailureCode(.cancelled)
            await server.setFailNextUploadURLErrors(1)
            let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
            let client = WeChatASRClient(pool: pool)
            defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
            try await client.start()
            try await client.send(syntheticTonePCM(milliseconds: 120))
            await #expect(throws: PluginError.self) { _ = try await client.finish() }
            let attempts = await server.snapshot().uploadAttempts.filter { !$0.isEnd && $0.sequence == 1 }
            #expect(attempts.count == 1)
        }
    }

    @Test @MainActor func finishPollsImmediatelyAndToleratesTransientPollURLErrors() async throws {
        // End upload produces one non-final revision; first poll must follow immediately
        // even though the server advertises the maximum 240 ms packet interval.
        do {
            let server = FakeWeChatServer(finalAfterPolls: 1)
            await server.setResponseIntervalMs(UInt64(WeChatASRProtocol.maxPacketIntervalMs))
            let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
            let client = WeChatASRClient(pool: pool)
            defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
            try await client.start()
            try await client.send(syntheticTonePCM(milliseconds: 120))
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
            let attempts = await server.snapshot().uploadAttempts
            let endUpload = attempts.first { $0.isEnd && $0.sequence > 0 }
            let firstPoll = attempts.first { $0.isEnd && $0.sequence == 0 }
            #expect(endUpload != nil && firstPoll != nil)
            if let endUpload, let firstPoll {
                #expect(firstPoll.timestamp - endUpload.timestamp < 0.18)
            }
        }

        // Three poll attempts fail with URLError; finish swallows that poll and retries later.
        do {
            let server = FakeWeChatServer(finalAfterPolls: 1)
            await server.setFailNextEndPollURLErrors(WeChatASRProtocol.uploadMaxAttempts)
            let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
            let client = WeChatASRClient(pool: pool)
            defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
            try await client.start()
            try await client.send(syntheticTonePCM(milliseconds: 120))
            let final = try await client.finish()
            #expect(final == "周四开会。\n\n请带上报价单。")
            let polls = await server.snapshot().uploadAttempts.filter { $0.isEnd && $0.sequence == 0 }
            #expect(polls.count == WeChatASRProtocol.uploadMaxAttempts + 1)
        }
    }

    @Test @MainActor func repeatedNoProgressResponsesDoNotRefreshFinalizationDeadline() async throws {
        let server = FakeWeChatServer(finalAfterPolls: 99)
        await server.setVaryEndDraft(false)
        let pool = WeChatASRStandbyPool(makeTransport: { server.makeTransport() })
        let client = WeChatASRClient(pool: pool, finalizationIdleTimeout: .milliseconds(300))
        defer { client.cancel(); Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        try await client.start()
        try await client.send(syntheticTonePCM(milliseconds: 120))
        let started = ContinuousClock.now
        do {
            _ = try await client.finish()
            Issue.record("Expected finalization timeout for repeated no-progress responses")
        } catch {
            #expect(error is PluginError)
            #expect(error.localizedDescription.contains("无进展"))
        }
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .seconds(2))
    }

    // Opt in with a synthetic mono 16 kHz signed little-endian PCM file (no FreeASR needed).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_PCM"] != nil), .timeLimit(.minutes(3)))
    @MainActor func nativeWeChatStreamsAndReturnsPolishedText() async throws {
        let pool = WeChatASRStandbyPool()
        defer { Task { await pool.teardown(clearCredentials: true, disableFastWake: true) } }
        let path = try #require(ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_PCM"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let clock = ContinuousClock()

        func runOnce(label: String) async throws -> (final: String, connect: Duration) {
            let client = WeChatASRClient(pool: pool)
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
            // Match the controller: capture audio immediately while the network handshake
            // proceeds, instead of waiting for start() before sending the first chunks.
            let startTask = Task { @MainActor in
                try await client.start()
                return started.duration(to: clock.now)
            }
            var nextSend = clock.now
            for offset in stride(from: 0, to: data.count, by: 3200) {
                let end = min(offset + 3200, data.count)
                try await client.send(data.subdata(in: offset..<end))
                nextSend += .milliseconds(100)
                try await clock.sleep(until: nextSend)
            }
            let liveUpdates = updates
            let stopped = clock.now
            let connectDuration: Duration
            do {
                connectDuration = try await startTask.value
            } catch {
                throw error
            }
            let final = try await client.finish()
            let latency = stopped.duration(to: clock.now)
            print("WeChat native live test (\(label)): connect=\(connectDuration), updates before stop=\(liveUpdates), first draft=\(String(describing: firstDraft)), stop to final=\(latency), finalUTF16=\(final.utf16.count)")
            #expect(liveUpdates > 0)
            #expect(!final.isEmpty)
            return (final, connectDuration)
        }

        let (coldFinal, _) = try await runOnce(label: "cold")
        for term in (ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_TERMS"] ?? "").split(separator: "|") {
            #expect(coldFinal.contains(term))
        }
        let (warmFinal, _) = try await runOnce(label: "warm")
        #expect(!warmFinal.isEmpty)

        // Verify Option C fast-wake standby after idle pause + live RFC 6455 WebSocket ping!
        await pool.setFastWakeEnabled(true)
        try await waitUntil(timeoutIterations: 1500) { await pool.currentStatus() == .ready }
        try await Task.sleep(for: .seconds(5))
        let pingOK = await pool.pingStandbyForTesting()
        print("WeChat standby live ping after 5s idle: ok=\(pingOK)")
        #expect(pingOK)
        #expect(await pool.hasAliveStandbyChannel())
        let (fastFinal, fastConnect) = try await runOnce(label: "fast-wake")
        #expect(!fastFinal.isEmpty)
        #expect(fastConnect < .milliseconds(200))
        await pool.teardown(clearCredentials: true, disableFastWake: true)
    }

    // MARK: - Offline Test Fixtures

    private func syntheticTonePCM(milliseconds: Int) -> Data {
        let sampleCount = milliseconds * 16
        var pcm = Data(capacity: sampleCount * 2)
        for index in 0..<sampleCount {
            let sample = Int16(sin(Double(index) * 2.0 * .pi * 440.0 / 16_000.0) * 10_000.0)
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        return pcm
    }

    @MainActor private func waitUntil(timeoutIterations: Int = 400, _ condition: () async -> Bool) async throws {
        for _ in 0..<timeoutIterations {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw PluginError.invalid("等待微信待命池状态超时。")
    }

    private actor SleepRecorder {
        private var recorded: [Duration] = []
        func record(_ duration: Duration) { recorded.append(duration) }
        func all() -> [Duration] { recorded }
    }

    private actor FakeWeChatServer {
        struct UploadAttempt: Sendable {
            let sequence: UInt64
            let isEnd: Bool
            let taskID: String
            let timestamp: TimeInterval
        }

        enum SocketFailure: Sendable {
            case network, plugin, cancellation
        }

        struct Snapshot: Sendable {
            var transportsCreated = 0
            var transportsInvalidated = 0
            var httpRequests = 0
            var genUinCalls = 0
            var wsOpens = 0
            var wsCloses = 0
            var openSocketAttempts: [Bool] = []
            var activeUploads = 0
            var maxActiveUploads = 0
            var uploadAttempts: [UploadAttempt] = []
            var isEndStartedWhileUploadActive = 0
        }

        private var stats = Snapshot()
        private let finalAfterPolls: Int
        private var lastEndSequence: UInt64 = 0
        private var endPolls = 0
        private var nextUin: UInt64 = 8848070726464600
        private var scene1AESByDevice: [String: String] = [:]
        private var scene2AESByUin: [UInt64: String] = [:]
        private var rejectOpenNotifyRemaining = 0
        private var failTimestampRemaining = 0
        private var shouldPauseGenUin = false
        private var genUinPaused = false
        private var genUinResumeWaiter: CheckedContinuation<Void, Never>?
        private var latestSocket: FakeWeChatSocket?
        private var uploadResponseDelay: Duration = .zero
        private var openNotifyAckDelay: Duration = .zero
        private var responseIntervalMs: UInt64?
        private var failUploadURLErrorsRemaining = 0
        private var failEndPollURLErrorsRemaining = 0
        private var heldUploadSequences: Set<UInt64> = []
        private var varyEndDraft = true
        private var distinctDraftsBySequence = false
        private var openSocketFailuresRemaining = 0
        private var openSocketFailure: SocketFailure = .network
        private var uploadFailureCode: URLError.Code = .networkConnectionLost

        private var invalidatedTransportIDs: Set<UUID> = []

        init(finalAfterPolls: Int = 0) {
            self.finalAfterPolls = finalAfterPolls
        }

        nonisolated func makeTransport() -> any WeChatASRTransport {
            let id = UUID()
            Task { await self.recordTransportCreated() }
            return FakeWeChatTransport(id: id, server: self)
        }

        func snapshot() -> Snapshot { stats }
        func rejectNextOpenNotify(count: Int) { rejectOpenNotifyRemaining = count }
        func failNextTimestamps(count: Int) { failTimestampRemaining = count }
        func pauseNextGenUin() { shouldPauseGenUin = true; genUinPaused = false }
        func isPausedAtGenUin() -> Bool { genUinPaused }
        func setUploadResponseDelay(_ delay: Duration) { uploadResponseDelay = delay }
        func setOpenNotifyAckDelay(_ delay: Duration) { openNotifyAckDelay = delay }
        func setResponseIntervalMs(_ value: UInt64?) { responseIntervalMs = value }
        func setFailNextUploadURLErrors(_ count: Int) { failUploadURLErrorsRemaining = count }
        func setFailNextEndPollURLErrors(_ count: Int) { failEndPollURLErrorsRemaining = count }
        func holdUpload(sequence: UInt64) { heldUploadSequences.insert(sequence) }
        func releaseUpload(sequence: UInt64) { heldUploadSequences.remove(sequence) }
        func setVaryEndDraft(_ value: Bool) { varyEndDraft = value }
        func setDistinctDraftsBySequence(_ value: Bool) { distinctDraftsBySequence = value }
        func setUploadFailureCode(_ code: URLError.Code) { uploadFailureCode = code }
        func failNextOpenSockets(count: Int, failure: SocketFailure = .network) {
            openSocketFailuresRemaining = count
            openSocketFailure = failure
        }

        func resumePausedGenUin() {
            shouldPauseGenUin = false
            genUinPaused = false
            let waiter = genUinResumeWaiter
            genUinResumeWaiter = nil
            waiter?.resume()
        }

        func forceCloseLatestSocket() async {
            await latestSocket?.failFromServer()
        }

        func recordTransportCreated() { stats.transportsCreated += 1 }
        func recordTransportInvalidated(id: UUID) {
            guard invalidatedTransportIDs.insert(id).inserted else { return }
            stats.transportsInvalidated += 1
        }
        func recordWSClosed() { stats.wsCloses += 1 }

        func handleHTTP(_ request: URLRequest) async throws -> (Data, Int) {
            stats.httpRequests += 1
            let path = request.url?.path ?? ""
            let body = request.httpBody ?? Data()
            switch path {
            case "/timestamp":
                if failTimestampRemaining > 0 {
                    failTimestampRemaining -= 1
                    return (Data(), 503)
                }
                let serverMs = UInt64(Date().timeIntervalSince1970 * 1000)
                return (WeChatProtobuf.encodeField(1, varint: serverMs), 200)

            case "/oauth_pubkey_v2":
                let plain = try WeChatAES.decrypt(body, key: WeChatASRProtocol.channelKey)
                let fields = try WeChatProtobuf.decode(plain)
                let clientPubHex = fields.last(where: { $0.number == 1 })?.bytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let serverPair = try WeChatSecp128r1.generateKeyPair()
                let sharedAES = try WeChatSecp128r1.sharedAESKey(privateKey: serverPair.privateKey, serverPublicKeyHex: clientPubHex)
                let scene = request.value(forHTTPHeaderField: "kb-scene") ?? "1"
                let uin = UInt64(request.value(forHTTPHeaderField: "kb-uin") ?? "0") ?? 0
                let token = "tok-\(stats.httpRequests)"
                if scene == "1" {
                    scene1AESByDevice[token] = sharedAES
                } else if uin > 0 {
                    scene2AESByUin[uin] = sharedAES
                }
                var resp = Data()
                resp.append(WeChatProtobuf.encodeField(2, string: serverPair.publicKeyHex))
                resp.append(WeChatProtobuf.encodeField(4, string: token))
                return (try WeChatAES.encrypt(resp, key: WeChatASRProtocol.channelKey), 200)

            case "/gen_uin_v2":
                stats.genUinCalls += 1
                if shouldPauseGenUin {
                    genUinPaused = true
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        genUinResumeWaiter = continuation
                    }
                    try Task.checkCancellation()
                }
                let token = request.value(forHTTPHeaderField: "kb-genuintoken") ?? ""
                guard let aes = scene1AESByDevice[token] else { return (Data(), 401) }
                _ = try WeChatAES.decrypt(body, key: aes)
                nextUin += 1
                let assigned = nextUin
                let resp = WeChatProtobuf.encodeField(2, varint: assigned)
                return (try WeChatAES.encrypt(resp, key: aes), 200)

            case "/api_v2":
                let uin = UInt64(request.value(forHTTPHeaderField: "kb-uin") ?? "0") ?? 0
                guard let aes = scene2AESByUin[uin] else { return (Data(), 401) }
                let compressed = try WeChatAES.decrypt(body, key: aes)
                let wrapped = try WeChatSnappy.decompress(compressed)
                let outerFields = try WeChatProtobuf.decode(wrapped)
                guard let innerData = outerFields.last(where: { $0.number == 1 })?.bytes else { return (Data(), 400) }
                let innerFields = try WeChatProtobuf.decode(innerData)
                let voiceID = innerFields.last(where: { $0.number == 2 })?.bytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let seq = innerFields.last(where: { $0.number == 7 })?.varint ?? 1
                let isEnd = (innerFields.last(where: { $0.number == 6 })?.varint ?? 0) > 0
                let isPoll = isEnd && seq == 0
                let taskID = request.value(forHTTPHeaderField: "kb-taskid") ?? ""
                let timestamp = ProcessInfo.processInfo.systemUptime

                stats.uploadAttempts.append(
                    UploadAttempt(sequence: seq, isEnd: isEnd, taskID: taskID, timestamp: timestamp)
                )
                if isEnd && stats.activeUploads > 0 {
                    stats.isEndStartedWhileUploadActive += 1
                }
                stats.activeUploads += 1
                stats.maxActiveUploads = max(stats.maxActiveUploads, stats.activeUploads)
                defer { stats.activeUploads -= 1 }

                if !isPoll, failUploadURLErrorsRemaining > 0 {
                    failUploadURLErrorsRemaining -= 1
                    throw URLError(uploadFailureCode)
                }
                if isPoll, failEndPollURLErrorsRemaining > 0 {
                    failEndPollURLErrorsRemaining -= 1
                    throw URLError(.timedOut)
                }
                if !isPoll {
                    while heldUploadSequences.contains(seq) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    if !isEnd, uploadResponseDelay > .zero {
                        try await Task.sleep(for: uploadResponseDelay)
                    }
                }

                if isEnd, seq > 0 {
                    lastEndSequence = seq
                    endPolls = 0
                } else if isEnd {
                    endPolls += 1
                }
                let isFinal = isEnd && endPolls >= finalAfterPolls
                let text: String
                if isFinal {
                    text = "周四开会请带上报价单"
                } else if isEnd {
                    text = varyEndDraft ? "周四开会，正在修订第 \(endPolls) 段" : "周四开会"
                } else {
                    text = distinctDraftsBySequence ? "草稿\(seq)" : "周四开会"
                }
                let acknowledged = isEnd ? lastEndSequence : seq
                let responseSequence = isEnd ? acknowledged + UInt64(endPolls) + 10 : seq

                var respPB = Data()
                respPB.append(WeChatProtobuf.encodeField(2, string: voiceID))
                respPB.append(WeChatProtobuf.encodeField(3, varint: responseSequence))
                respPB.append(WeChatProtobuf.encodeField(4, string: text))
                respPB.append(WeChatProtobuf.encodeField(14, varint: acknowledged))
                if let responseIntervalMs {
                    respPB.append(WeChatProtobuf.encodeField(6, varint: responseIntervalMs))
                }
                if isFinal {
                    respPB.append(WeChatProtobuf.encodeField(5, varint: 1))
                    respPB.append(WeChatProtobuf.encodeField(13, string: "周四开会，请带上报价单。"))
                    respPB.append(WeChatProtobuf.encodeField(15, string: "周四开会。\n\n请带上报价单。"))
                    respPB.append(WeChatProtobuf.encodeField(17, varint: 1))
                    respPB.append(WeChatProtobuf.encodeField(18, varint: 1))
                    respPB.append(WeChatProtobuf.encodeField(19, varint: 1))
                } else {
                    respPB.append(WeChatProtobuf.encodeField(17, varint: 2))
                }
                let wrappedResp = WeChatSnappy.compress(WeChatProtobuf.encodeField(1, bytes: respPB))
                if let activeSocket = latestSocket {
                    var pushInfo = Data()
                    pushInfo.append(WeChatProtobuf.encodeField(1, varint: 13))
                    pushInfo.append(WeChatProtobuf.encodeField(4, bytes: wrappedResp))
                    let encPush = try WeChatAES.encrypt(pushInfo, key: aes)
                    let notifyBody = WeChatProtobuf.encodeField(5, bytes: encPush)
                    var outer = Data()
                    outer.append(WeChatProtobuf.encodeField(3, string: "notify"))
                    outer.append(WeChatProtobuf.encodeField(4, bytes: notifyBody))
                    await activeSocket.enqueueIncoming(.data(outer))
                }
                return (try WeChatAES.encrypt(wrappedResp, key: aes), 200)

            default:
                return (Data(), 404)
            }
        }

        func openSocket(proxy: Bool) throws -> FakeWeChatSocket {
            stats.openSocketAttempts.append(proxy)
            if openSocketFailuresRemaining > 0 {
                openSocketFailuresRemaining -= 1
                switch openSocketFailure {
                case .network: throw URLError(.cannotConnectToHost)
                case .plugin: throw PluginError.invalid("模拟握手失败")
                case .cancellation: throw CancellationError()
                }
            }
            stats.wsOpens += 1
            let shouldReject = rejectOpenNotifyRemaining > 0
            if shouldReject { rejectOpenNotifyRemaining -= 1 }
            let socket = FakeWeChatSocket(
                server: self,
                ackStatus: shouldReject ? 401 : 200,
                ackDelay: openNotifyAckDelay
            )
            latestSocket = socket
            return socket
        }
    }

    private final class FakeWeChatTransport: WeChatASRTransport {
        private struct RouteState {
            var proxyActive = false
            var activations = 0
        }

        private let id: UUID
        private let server: FakeWeChatServer
        private let route = OSAllocatedUnfairLock(initialState: RouteState())

        init(id: UUID, server: FakeWeChatServer) {
            self.id = id
            self.server = server
        }

        func performHTTP(_ request: URLRequest) async throws -> (Data, Int) {
            try await server.handleHTTP(request)
        }

        func openWebSocket(_ request: URLRequest) async throws -> any WeChatWebSocketConnection {
            try await server.openSocket(proxy: isUsingSystemProxyFallback)
        }

        func invalidate() {
            Task { await server.recordTransportInvalidated(id: id) }
        }

        @discardableResult
        func activateSystemProxyFallback() -> Bool {
            route.withLock { state in
                guard !state.proxyActive else { return false }
                state.proxyActive = true
                state.activations += 1
                return true
            }
        }

        var isUsingSystemProxyFallback: Bool {
            route.withLock(\.proxyActive)
        }

        var activations: Int { route.withLock(\.activations) }
    }

    private actor FakeWeChatSocketState {
        private let server: FakeWeChatServer
        private let ackStatus: UInt64
        private let ackDelay: Duration
        private var ackPending = false
        private var pendingIncoming: [WeChatSocketMessage] = []
        private var queue: [Result<WeChatSocketMessage, Error>] = []
        private var waiter: CheckedContinuation<WeChatSocketMessage, Error>?
        private var closed = false
        private var closeRecorded = false
        private var pingContinuations: [CheckedContinuation<Void, Error>] = []

        init(server: FakeWeChatServer, ackStatus: UInt64, ackDelay: Duration = .zero) {
            self.server = server
            self.ackStatus = ackStatus
            self.ackDelay = ackDelay
        }

        func send(_ data: Data) async throws {
            guard !closed else { throw PluginError.invalid("socket closed") }
            // Reply with WS ACK frame containing ackStatus. Pushes arriving before the
            // delayed ACK are queued behind it, matching server ordering.
            let http = WeChatProtobuf.encodeField(2, varint: ackStatus)
            let ack = WeChatProtobuf.encodeField(4, bytes: http)
            if ackDelay > .zero {
                ackPending = true
                do {
                    try await Task.sleep(for: ackDelay)
                } catch {
                    ackPending = false
                    throw error
                }
                ackPending = false
                guard !closed else { throw PluginError.invalid("socket closed") }
                enqueue(.success(.data(ack)))
                let deferred = pendingIncoming
                pendingIncoming.removeAll()
                for message in deferred { enqueue(.success(message)) }
                return
            }
            enqueue(.success(.data(ack)))
        }

        func enqueueIncoming(_ message: WeChatSocketMessage) {
            guard !closed else { return }
            if ackPending {
                pendingIncoming.append(message)
                return
            }
            enqueue(.success(message))
        }

        func failFromServer() {
            guard !closed else { return }
            closed = true
            recordCloseOnce()
            enqueue(.failure(PluginError.invalid("simulated server close")))
        }

        func sendPing() async throws {
            guard !closed else { throw PluginError.invalid("socket closed") }
            return try await withCheckedThrowingContinuation { continuation in
                pingContinuations.append(continuation)
            }
        }

        func resolvePing(_ result: Result<Void, Error>) {
            let continuations = pingContinuations
            pingContinuations.removeAll(keepingCapacity: false)
            for continuation in continuations {
                continuation.resume(with: result)
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            recordCloseOnce()
            enqueue(.failure(CancellationError()))
        }

        func receive() async throws -> WeChatSocketMessage {
            if !queue.isEmpty {
                return try queue.removeFirst().get()
            }
            if closed {
                throw CancellationError()
            }
            return try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
            }
        }

        private func enqueue(_ item: Result<WeChatSocketMessage, Error>) {
            if let existing = waiter {
                waiter = nil
                existing.resume(with: item)
            } else {
                queue.append(item)
            }
        }

        private func recordCloseOnce() {
            guard !closeRecorded else { return }
            closeRecorded = true
            Task { await server.recordWSClosed() }
        }
    }

    private final class FakeWeChatSocket: WeChatWebSocketConnection {
        private let state: FakeWeChatSocketState

        init(server: FakeWeChatServer, ackStatus: UInt64, ackDelay: Duration = .zero) {
            self.state = FakeWeChatSocketState(server: server, ackStatus: ackStatus, ackDelay: ackDelay)
        }

        func send(_ data: Data) async throws { try await state.send(data) }
        func receive() async throws -> WeChatSocketMessage { try await state.receive() }
        func sendPing(timeout: Duration) async throws { try await state.sendPing() }
        func close() { Task { await state.close() } }
        func enqueueIncoming(_ message: WeChatSocketMessage) async { await state.enqueueIncoming(message) }
        func failFromServer() async { await state.failFromServer() }
        func resolvePing(_ result: Result<Void, Error>) async { await state.resolvePing(result) }
    }

    @Test func continuationGateResolvesOnlyOnceAcrossConcurrentCallers() async throws {
        let gate = WeChatContinuationGate()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask {
                    gate.resume(with: index.isMultiple(of: 2) ? nil : PluginError.invalid("late ping"))
                }
            }
        }
    }
}
