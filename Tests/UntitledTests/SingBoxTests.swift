import Foundation
import Network
import Testing
import UntitledPluginSDK
@testable import UntitledHost
@testable import UntitledComposition
@testable import UntitledPluginSingBox

@Suite(.serialized) @MainActor
struct SingBoxTests {
    private static let direct = #"{"outbounds":[{"type":"direct","tag":"direct"}]}"#

    private func temporary() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func configurationOnlyOpensOneLoopbackListener() throws {
        let input = #"""
            {"inbounds":[{"type":"tun","tag":"tun","auto_route":true},
            {"type":"mixed","tag":"mixed","listen":"0.0.0.0","listen_port":8080,"set_system_proxy":true,"users":[{"username":"u","password":"secret"}]}],
            "services":[{"type":"resolved"}],"experimental":{"clash_api":{"external_controller":"0.0.0.0:9090"}},
            "outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}
            """#
        let prepared = try SingBoxConfiguration.prepare(Data(input.utf8))
        let json = try #require(JSONSerialization.jsonObject(with: prepared) as? [String: Any])
        let inbounds = try #require(json["inbounds"] as? [[String: AnyHashable]])
        #expect(inbounds == [["type": "mixed", "tag": "mixed", "listen": "127.0.0.1", "listen_port": 18178, "set_system_proxy": false]])
        #expect(json["services"] == nil && json["experimental"] == nil)
        #expect((json["route"] as? [String: String])?["final"] == "direct")
        #expect(throws: PluginError.self) { try SingBoxConfiguration.prepare(Data("https://example.org/sub".utf8)) }
        #expect(throws: PluginError.self) { try SingBoxConfiguration.prepare(Data(repeating: 0x20, count: 262_145)) }
        #expect(throws: PluginError.self) {
            try SingBoxConfiguration.prepare(Data(#"{"outbounds":[{"type":"direct"}],"endpoints":[{"type":"wireguard","system":true}]}"#.utf8))
        }
    }

    @Test func flatNodeSelectionPreservesRoutingAndReplacesUserSuppliedController() throws {
        let raw = Data(#"{"outbounds":[{"type":"direct","tag":"JP Tokyo"},{"type":"direct","tag":"HK"}],"route":{"final":"HK","rules":[{"domain":"example.org","outbound":"JP Tokyo"}]},"experimental":{"clash_api":{"external_controller":"0.0.0.0:9999","external_ui":"untrusted"}}}"#.utf8)
        let sanitized = try SingBoxConfiguration.prepare(raw)
        let original = try SingBoxNodePlan(configuration: sanitized)
        let group = try #require(original.groups.first)
        #expect(group.tags == ["HK", "JP Tokyo"] && group.initial == "HK")
        let plan = try SingBoxNodePlan(configuration: sanitized, choices: [group.id: "JP Tokyo"])
        let endpoint = SingBoxNodeEndpoint(port: 30012)
        let json = try #require(JSONSerialization.jsonObject(with: plan.encoded(for: endpoint)) as? [String: Any])
        let route = try #require(json["route"] as? [String: Any])
        #expect(route["final"] as? String == group.id)
        #expect((route["rules"] as? [[String: String]])?.first?["outbound"] == "JP Tokyo")
        let outbounds = try #require(json["outbounds"] as? [[String: Any]])
        #expect(outbounds.last?["default"] as? String == "JP Tokyo")
        let clash = try #require((json["experimental"] as? [String: [String: String]])?["clash_api"])
        #expect(clash == ["external_controller": "127.0.0.1:30012", "secret": endpoint.secret])
    }

    @Test func configuredSelectorsKeepTheirRoutesAndFlagsDoNotGuessUnknownTags() throws {
        let raw = Data(#"{"outbounds":[{"type":"direct","tag":"a"},{"type":"direct","tag":"b"},{"type":"selector","tag":"出口","default":"b","outbounds":["a","b"]}],"route":{"final":"出口"}}"#.utf8)
        let plan = try SingBoxNodePlan(configuration: SingBoxConfiguration.prepare(raw), choices: ["出口": "removed"])
        #expect(plan.groups == [.init(id: "出口", title: "出口", tags: ["a", "b"], initial: "b")])
        let json = try #require(JSONSerialization.jsonObject(with: plan.encoded(for: nil)) as? [String: Any])
        #expect((json["route"] as? [String: String])?["final"] == "出口")
        #expect((json["outbounds"] as? [[String: Any]])?.count == 3)
        #expect(SingBoxNodeRegion.infer(from: "🇯🇵 测试线路")?.flag == "🇯🇵")
        #expect(SingBoxNodeRegion.infer(from: "中国香港 01")?.flag == "🇭🇰")
        #expect(SingBoxNodeRegion.infer(from: "SG-01")?.flag == "🇸🇬")
        #expect(SingBoxNodeRegion.infer(from: "Premium-usenet") == nil)
    }

    @Test func profileCRUDPersistsOnlyMetadataAndKeepsPreviousStateOnFailure() throws {
        let folder = try temporary(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("profiles.json")
        var items: [UUID: Data] = [:]
        var rejectDelete = false
        let secrets = SingBoxProfiles.Secrets(read: { items[$0] }, save: { items[$0] = $1 }, delete: {
            if rejectDelete { throw CocoaError(.fileWriteNoPermission) }
            items[$0] = nil
        })
        let library = try SingBoxProfiles(url: url, secrets: secrets)
        try library.add(name: " A ", configuration: Self.direct)
        try library.add(name: "B", configuration: Self.direct)
        let first = library.profiles[0].id, second = library.profiles[1].id
        #expect(library.selected == first)
        try library.rename(first, name: "Office")
        try library.select(second)
        try library.saveNode("出口 A", group: "选择组", for: second)
        try library.setUseSystemProxy(true)
        let loaded = try SingBoxProfiles(url: url, secrets: secrets)
        #expect(loaded.selected == second && loaded.useSystemProxy)
        #expect(loaded.profiles.map(\.name) == ["Office", "B"])
        #expect(loaded.nodeChoices(for: first).isEmpty && loaded.nodeChoices(for: second)["选择组"] == "出口 A")
        #expect(items[second] == Data(Self.direct.utf8))
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("outbounds"))
        rejectDelete = true
        #expect(throws: CocoaError.self) { try loaded.delete(second) }
        #expect(loaded.selected == second && loaded.profiles.count == 2)
        rejectDelete = false
        try loaded.delete(second)
        #expect(loaded.selected == first && items[second] == nil && loaded.nodeChoices(for: second).isEmpty)
        try loaded.delete(first)
        #expect(loaded.selected == nil && items.isEmpty)
    }

    @Test func systemProxyRestoresOnlyOwnedSettingsAndSurvivesRecreation() throws {
        let folder = try temporary(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("system-proxy.plist")
        let before: [String: Any] = ["HTTPEnable": 0, "HTTPPort": 3128, "HTTPProxy": "other-proxy",
            "ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "https://example.org/proxy.pac",
            "ExceptionsList": ["*.local"]]
        var current: SystemProxyManager.Configurations = ["ethernet": before, "wifi": [:]]
        var currentLocationOnly = [Bool]()
        let driver: SystemProxyManager.Edit = { location, transform in
            currentLocationOnly.append(location)
            for (service, configuration) in try transform(current) { current[service] = configuration }
        }
        let owner = "test.singbox"
        let manager = SystemProxyManager(journalURL: url, edit: driver)
        try manager.apply(owner: owner, port: 18178)
        #expect(manager.isPending(for: owner))
        #expect(current["wifi"]?["HTTPProxy"] as? String == "127.0.0.1")
        #expect(current["ethernet"]?["SOCKSPort"] as? Int == 18178)
        #expect(current["ethernet"]?["ProxyAutoConfigEnable"] as? Int == 0)
        #expect(throws: PluginError.self) { try manager.apply(owner: "test.second", port: 18179) }
        try manager.restore(owner: "test.second")
        #expect(manager.isPending(for: owner))
        current["ethernet"]?["HTTPSProxy"] = "user-edited"
        current["ethernet"]?["ExceptionsList"] = ["*.example.org"]
        let recovered = SystemProxyManager(journalURL: url, edit: driver)
        try recovered.restore(owner: nil)
        #expect(currentLocationOnly == [true, false])
        #expect(current["ethernet"]?["HTTPProxy"] as? String == "other-proxy")
        #expect(current["ethernet"]?["HTTPPort"] as? Int == 3128)
        #expect(current["ethernet"]?["ProxyAutoConfigEnable"] as? Int == 1)
        #expect(current["ethernet"]?["HTTPSProxy"] as? String == "user-edited")
        #expect(current["ethernet"]?["ExceptionsList"] as? [String] == ["*.example.org"])
        #expect(current["wifi"]?.isEmpty == true && !recovered.isPending(for: owner))
    }

    @Test func failedSystemApplyOrRestoreKeepsTheRecoveryRecord() throws {
        let folder = try temporary(); defer { try? FileManager.default.removeItem(at: folder) }
        var settings: SystemProxyManager.Configurations = ["wifi": [:]]
        var authorized = false
        let manager = SystemProxyManager(journalURL: folder.appendingPathComponent("proxy.plist")) { apply, transform in
            if !apply && !authorized { throw CocoaError(.fileWriteNoPermission) }
            for (service, configuration) in try transform(settings) { settings[service] = configuration }
            if apply { throw CocoaError(.fileWriteUnknown) } // commit succeeded but activating the settings did not
        }
        #expect(throws: CocoaError.self) { try manager.apply(owner: "test.singbox", port: 18178) }
        #expect(throws: CocoaError.self) { try manager.restore(owner: "test.singbox") }
        #expect(manager.isPending(for: "test.singbox"))
        authorized = true
        try manager.restore(owner: "test.singbox")
        #expect(settings["wifi"]?.isEmpty == true && !manager.isPending(for: "test.singbox"))
    }

    @Test func singBoxManifestMatchesThePackagedRuntimeAndOptionalDriver() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Plugins/sing-box/manifest.json"))
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        try manifest.validate()
        try PluginComposition.makeUIRegistry().validate(manifest)
        try PluginRuntimeRegistry([SingBoxPluginRuntime()]).validate(manifest)
        #expect(manifest.permissions?.first?.isOptional == true && manifest.permissions?.first?.id == .systemProxy)
    }

    @Test func localDelayResponseRequiresTheExpectedPathAndBearerHeader() async throws {
        let endpoint = try SingBoxKernel.nodeEndpoint()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: endpoint.port)!)
        let listener = try NWListener(using: parameters)
        let (readiness, status) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listener.stateUpdateHandler = { state in
            if case .ready = state { status.yield(true); status.finish() }
            if case .failed = state { status.yield(false); status.finish() }
            if case .cancelled = state { status.finish() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .utility))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let valid = request.hasPrefix("GET /proxies/HK%20One/delay?") && request.contains("timeout=5000")
                    && request.lowercased().contains("authorization: bearer \(endpoint.secret.lowercased())")
                let response = valid ? "HTTP/1.1 200 OK\r\nContent-Length: 12\r\nConnection: close\r\n\r\n{\"delay\":37}" :
                    "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global(qos: .utility))
        defer { listener.cancel() }
        var states = readiness.makeAsyncIterator()
        let ready = await states.next()
        try #require(ready == true)
        let api = SingBoxNodeAPI(endpoint: endpoint)
        defer { api.cancel() }
        let result = try await api.delay(tag: "HK One")
        #expect(result == 37)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_SINGBOX_INTEGRATION"] == "1"))
    func realKernelAcceptsAuthenticatedNodeSwitchWithUnicodeAndRejectsWrongToken() async throws {
        let executable = try #require(SingBoxKernel.installedExecutable)
        let folder = try temporary(); defer { try? FileManager.default.removeItem(at: folder) }
        let raw = Data(#"{"outbounds":[{"type":"direct","tag":"一"},{"type":"direct","tag":"🇯🇵 日本#2"},{"type":"selector","tag":"我的节点/组","outbounds":["一","🇯🇵 日本#2"]}]}"#.utf8)
        let plan = try SingBoxNodePlan(configuration: SingBoxConfiguration.prepare(raw))
        let endpoint = try SingBoxKernel.nodeEndpoint()
        let kernel = SingBoxKernel()
        defer { kernel.stop() }
        try await kernel.start(configuration: plan.encoded(for: endpoint), executable: executable, directory: folder)
        let api = SingBoxNodeAPI(endpoint: endpoint)
        let badAPI = SingBoxNodeAPI(endpoint: .init(port: endpoint.port))
        defer { api.cancel(); badAPI.cancel() }
        await #expect(throws: PluginError.self) { try await badAPI.select(group: "我的节点/组", tag: "一") }
        try await api.select(group: "我的节点/组", tag: "🇯🇵 日本#2")
        await #expect(throws: PluginError.self) { try await api.delay(tag: "🇯🇵 日本#2", target: "https://127.0.0.1:1/") }
        kernel.stop()
        #expect(await kernel.waitForStop())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_SINGBOX_INTEGRATION"] == "1"))
    func realKernelProxiesLoopbackRequestsAndReleasesThePortOverTenCycles() async throws {
        let executable = try #require(SingBoxKernel.installedExecutable)
        let config = try SingBoxConfiguration.prepare(Data(Self.direct.utf8))
        let folder = try temporary(); defer { try? FileManager.default.removeItem(at: folder) }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .utility))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global(qos: .utility))
        defer { listener.cancel() }
        for _ in 0..<30 {
            if let port = listener.port, port != .any { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let port = try #require(listener.port?.rawValue)
        try #require(port != 0)
        let kernel = SingBoxKernel()
        defer { kernel.stop() }
        for cycle in 0..<10 {
            try await kernel.start(configuration: config, executable: executable, directory: folder)
            if cycle == 0 {
                let other = SingBoxKernel()
                await #expect(throws: PluginError.self) { try await other.start(configuration: config, executable: executable, directory: folder) }
                for scheme in ["http", "socks5"] {
                    let curl = Process(), output = Pipe()
                    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                    curl.arguments = ["-fsS", "--max-time", "3", "--noproxy", "", "--proxy", "\(scheme)://127.0.0.1:18178", "http://127.0.0.1:\(port)/"]
                    curl.standardOutput = output
                    try curl.run()
                    curl.waitUntilExit()
                    #expect(curl.terminationStatus == 0 && output.fileHandleForReading.readDataToEndOfFile() == Data("OK".utf8))
                }
            }
            kernel.stop()
            #expect(await kernel.waitForStop())
            #expect(!kernel.isRunning)
        }
    }
}
