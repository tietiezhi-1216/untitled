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
        try library.setUseSystemProxy(true)
        let loaded = try SingBoxProfiles(url: url, secrets: secrets)
        #expect(loaded.selected == second && loaded.useSystemProxy)
        #expect(loaded.profiles.map(\.name) == ["Office", "B"])
        #expect(items[second] == Data(Self.direct.utf8))
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("outbounds"))
        rejectDelete = true
        #expect(throws: CocoaError.self) { try loaded.delete(second) }
        #expect(loaded.selected == second && loaded.profiles.count == 2)
        rejectDelete = false
        try loaded.delete(second)
        #expect(loaded.selected == first && items[second] == nil)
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
