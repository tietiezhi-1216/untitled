import Carbon
import Foundation
import Testing
@testable import UntitledCore
@testable import UntitledComposition
@testable import UntitledFeatureCapture
@testable import UntitledFeatureProxy
@testable import UntitledFeatureSharing
@testable import UntitledFeatureSpeech

@Suite("Modular Monolith v0.20.0", .serialized)
@MainActor
struct ModularMonolithTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("untitled-v020-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makePermissions(authorized: Set<HostPermissionID> = []) -> HostPermissionCenter {
        let ids: [HostPermissionID] = [
            .screenRecording, .accessibility, .inputMonitoring, .camera, .microphone, .bluetooth, .systemProxy
        ]
        return HostPermissionCenter(drivers: ids.map { id in
            HostPermissionDriver(
                descriptor: HostPermissionDescriptor(id: id, title: id.rawValue, summary: "", symbol: "lock"),
                status: { authorized.contains(id) ? .authorized : .notGranted },
                request: {},
                openSettings: {}
            )
        })
    }

    @Test func cleanV020VersionAndDefaultFeatureState() throws {
        #expect(HostInfo.version == "0.22.0")
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let modules = AppModules(
            capture: CaptureFeature(directory: dir, usesLiveHistory: false, usesLiveMouseRouting: false),
            sharing: PeripheralSharingFeature(isolated: true)
        )
        let store = AppModules.makeStore(
            modules: modules,
            directory: dir,
            permissions: makePermissions(),
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )

        #expect(store.isEnabled(.screenshot))
        #expect(store.isEnabled(.speech))
        #expect(store.isEnabled(.shortcuts))
        #expect(!store.isEnabled(.proxy))
        #expect(!store.isEnabled(.peripheralSharing))
        #expect(!store.isEnabled(.wirelessMic))
        #expect(!store.isEnabled(.music))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("state.json").path))
    }

    @Test func featureTogglePersistsAcrossReload() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let makeStore = {
            AppModules.makeStore(
                modules: AppModules(
                    capture: CaptureFeature(directory: dir, usesLiveHistory: false, usesLiveMouseRouting: false),
                    sharing: PeripheralSharingFeature(isolated: true)
                ),
                directory: dir,
                permissions: makePermissions(),
                ordinaryHotKeyDriver: .init { _, _ in {} }
            )
        }

        let first = makeStore()
        first.setEnabled(.proxy, true)
        first.setEnabled(.speech, false)

        let reloaded = makeStore()
        #expect(reloaded.isEnabled(.proxy))
        #expect(!reloaded.isEnabled(.speech))
    }

    @Test func customShortcutCommandAddAndDelete() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppModules.makeStore(
            modules: AppModules(
                capture: CaptureFeature(directory: dir, usesLiveHistory: false, usesLiveMouseRouting: false),
                sharing: PeripheralSharingFeature(isolated: true)
            ),
            directory: dir,
            permissions: makePermissions(),
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )

        let cmd = AppCommand(
            featureID: .shortcuts,
            title: "打开示例",
            action: .openURL,
            target: "https://example.com",
            hotKey: HotKey(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(cmdKey | shiftKey), key: "K")
        )
        try store.addCommand(cmd)
        #expect(store.commands(for: .shortcuts).contains(where: { $0.id == cmd.id }))

        store.deleteCommand(cmd.id)
        #expect(!store.commands(for: .shortcuts).contains(where: { $0.id == cmd.id }))
    }

    @Test func permissionClientEnforcesFeatureEnabledAndGrant() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let permissions = makePermissions(authorized: [.screenRecording])
        let store = AppModules.makeStore(
            modules: AppModules(
                capture: CaptureFeature(directory: dir, usesLiveHistory: false, usesLiveMouseRouting: false),
                sharing: PeripheralSharingFeature(isolated: true)
            ),
            directory: dir,
            permissions: permissions,
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )

        let captureClient = store.permissionClient(for: .screenshot)
        try captureClient.require([.screenRecording])
        #expect(throws: Error.self) {
            try captureClient.require([.microphone])
        }

        store.setEnabled(.screenshot, false)
        #expect(throws: Error.self) {
            try captureClient.require([.screenRecording])
        }
    }
}
