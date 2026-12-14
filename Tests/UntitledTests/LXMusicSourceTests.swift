import CFNetwork
import Foundation
import Testing
@testable import UntitledFeatureMusic

struct LXMusicSourceTests {
    @Test func proxyRoutingPreservesSystemConfiguration() {
        let https: [String: Any] = [
            kCFProxyTypeKey as String: kCFProxyTypeHTTPS as String,
            kCFProxyHostNameKey as String: "proxy.fixture.invalid",
            kCFProxyPortNumberKey as String: 8080,
        ]
        var socks = https
        socks[kCFProxyTypeKey as String] = kCFProxyTypeSOCKS as String
        let direct = [kCFProxyTypeKey as String: kCFProxyTypeNone as String]
        let pac = [kCFProxyTypeKey as String: kCFProxyTypeAutoConfigurationURL as String]
        #expect(LXHTTPSRoute.select([https, socks], environment: ["NO_PROXY": "localhost"]) == .systemProxy)
        #expect(LXHTTPSRoute.select([direct], environment: [:]) == .direct)
        #expect(LXHTTPSRoute.select([https, direct], environment: [:]) == nil)
        #expect(LXHTTPSRoute.select([pac, https], environment: [:]) == nil)
        #expect(LXHTTPSRoute.select([https], environment: ["HTTPS_PROXY": "http://proxy.fixture.invalid:8080"]) == nil)
        let configuration = LXHTTPSRoute.proxyConfiguration(timeout: 2)
        #expect(configuration.connectionProxyDictionary == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.timeoutIntervalForResource == 2)
    }
    @Test func signedHelperHandlesPlaybackAndStopsHungScripts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try await stageHelper(in: directory)
        let script = Data(#"""
        /** @name Generated LX fixture */
        const { EVENT_NAMES, on, send, request, utils, currentScriptInfo } = lx;
        if (currentScriptInfo.name !== 'Generated LX fixture') throw new Error();
        if (typeof fetch !== 'undefined' || typeof process !== 'undefined' || typeof require !== 'undefined') throw new Error();
        on(EVENT_NAMES.request, async ({ source, action, info }) => {
          if (source !== 'kw' || action !== 'musicUrl') throw new Error();
          const input = utils.buffer.from('测试');
          const restored = await utils.zlib.inflate(await utils.zlib.deflate(input));
          if (utils.buffer.bufToString(restored) !== '测试') throw new Error();
          if (utils.crypto.md5('abc') !== '900150983cd24fb0d6963f7d28e17f72') throw new Error();
          await new Promise((resolve, reject) => {
            request('https://127.0.0.1/fixture', {}, error => error ? resolve() : reject());
          });
          return `https://1.1.1.1/${info.musicInfo.meta.id}/${info.type}`;
        });
        setTimeout(() => send(EVENT_NAMES.inited, { sources: {
          kw: { type: 'music', actions: ['musicUrl'], qualitys: ['320k', 'invalid', '128k'] },
          local: { type: 'music', actions: ['musicUrl'], qualitys: [] },
        } }), 20);
        """#.utf8)
        let expected = LXSourceCapabilities(platforms: ["kw": ["128k", "320k"]])
        #expect(try await LXMusicSource.inspect(script, helperURL: helper) == expected)
        let info = Data(#"{"meta":{"id":"generated"}}"#.utf8)
        let url = try await LXMusicSource.resolve(script, platform: "kw", musicInfo: info, quality: "320k", helperURL: helper)
        #expect(url.absoluteString == "https://1.1.1.1/generated/320k")
        let privateResult = Data(String(decoding: script, as: UTF8.self).replacingOccurrences(of: "https://1.1.1.1/", with: "https://127.0.0.1/").utf8)
        await #expect(throws: (any Error).self) {
            try await LXMusicSource.resolve(privateResult, platform: "kw", musicInfo: info, quality: "320k", helperURL: helper)
        }

        let hung = Data("while (true) {}".utf8)
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            try await LXMusicSource.inspect(hung, helperURL: helper, deadline: .milliseconds(250))
        }
        #expect(start.duration(to: .now) < .seconds(3))
        let operation = Task { try await LXMusicSource.inspect(hung, helperURL: helper) }
        try await Task.sleep(for: .milliseconds(150))
        let cancellation = ContinuousClock.now
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(cancellation.duration(to: .now) < .seconds(3))
        #expect(try await LXMusicSource.inspect(script, helperURL: helper) == expected)
    }

    private func stageHelper(in directory: URL) async throws -> URL {
        let contents = directory.appendingPathComponent("LXFixture.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let hook = root.appendingPathComponent("Features/Music/Tools/stage-app-resources.sh")
        let stage = Process()
        stage.executableURL = URL(fileURLWithPath: "/bin/bash")
        stage.arguments = [hook.path, contents.path]
        stage.environment = ProcessInfo.processInfo.environment.merging([
            "UNTITLED_SIGNING_IDENTITY": "-", "TMPDIR": directory.path,
        ]) { _, testValue in testValue }
        let status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
            stage.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try stage.run() } catch { continuation.resume(throwing: error) }
        }
        try #require(status == 0)
        return contents.appendingPathComponent("Helpers/UntitledLXMusicSource")
    }
}
