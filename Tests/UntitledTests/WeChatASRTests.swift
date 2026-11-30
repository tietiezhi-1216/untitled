import Foundation
import Testing
import UntitledPluginSDK
@testable import UntitledPluginSpeech

struct WeChatASRTests {
    @Test func commitsOnlyConfirmedResultsAfterStopAndPreservesParagraphs() throws {
        let final = try WeChatLiveUpdate.decode(.string(
            #"{"phase":"done","text":"周四开会。\n\n请带上报价单。","completion":"confirmed","polished":true}"#
        ))
        #expect(throws: PluginError.self) { try final.finalText(afterFinish: false) }
        #expect(try final.finalText(afterFinish: true) == "周四开会。\n\n请带上报价单。")

        for json in [
            #"{"phase":"finishing","text":"周三，不，周四","completion":"confirmed"}"#,
            #"{"phase":"done","text":"草稿","completion":null}"#,
            #"{"phase":"done","text":"草稿","completion":"no_text"}"#,
            #"{"phase":"done","completion":"confirmed"}"#,
        ] {
            let update = try WeChatLiveUpdate.decode(.string(json))
            #expect(throws: PluginError.self) { try update.finalText(afterFinish: true) }
        }
        let empty = try WeChatLiveUpdate.decode(.string(#"{"phase":"done","text":"","completion":"no_text"}"#))
        #expect(try empty.finalText(afterFinish: true).isEmpty)
    }

    @Test func rejectsUnexpectedFramesAndBoundsText() throws {
        let oversized = String(repeating: "😀", count: DoubaoASRLimits.textLength / 2 + 1)
        let json = try JSONSerialization.data(withJSONObject: ["phase": "recording", "text": oversized])
        #expect(throws: PluginError.self) { try WeChatLiveUpdate.decode(.string(String(decoding: json, as: UTF8.self))) }
        #expect(throws: PluginError.self) { try WeChatLiveUpdate.decode(.data(Data())) }
        #expect(throws: PluginError.self) { try WeChatLiveUpdate.decode(.string(#"{"phase":"unsupported"}"#)) }
    }

    // Opt in with a synthetic mono 16 kHz signed little-endian PCM file and a running FreeASR.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_PCM"] != nil), .timeLimit(.minutes(3)))
    @MainActor func freeASRStreamsAndReturnsPolishedText() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_PCM"])
        let fixture = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? fixture.close() }
        let client = WeChatASRClient()
        defer { client.cancel() }
        let clock = ContinuousClock()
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
        var nextSend = clock.now
        while let pcm = try fixture.read(upToCount: 3200), !pcm.isEmpty {
            try await client.send(pcm)
            nextSend += .milliseconds(100)
            try await clock.sleep(until: nextSend)
        }
        let liveUpdates = updates
        let stopped = clock.now
        let final = try await client.finish()
        let latency = stopped.duration(to: clock.now)
        print("WeChat live test: updates before stop=\(liveUpdates), first draft=\(String(describing: firstDraft)), stop to final=\(latency)")
        #expect(liveUpdates > 0)
        #expect(final.contains("\n\n"))
        for term in (ProcessInfo.processInfo.environment["UNTITLED_WECHAT_TEST_TERMS"] ?? "").split(separator: "|") {
            #expect(final.contains(term))
        }
    }
}
