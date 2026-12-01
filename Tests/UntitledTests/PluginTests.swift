import AppKit
import Carbon
import CryptoKit
import Foundation
import SwiftUI
import Testing
import UntitledPluginSDK
@testable import UntitledHost
@testable import UntitledPluginCapture
@testable import UntitledPluginSharing
@testable import UntitledPluginSpeech
@testable import UntitledComposition

@Suite(.serialized)
struct PluginTests {
    @Test @MainActor func importIndependentAndPreRenameArchives() async throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PluginStore(directory: directory.appendingPathComponent("Installed"))
        let repositories = [
            "https://github.com/alice/independent-plugin",
            "https://github.com/tietiezhi-1216/tietiezhi-tools",
        ]
        for (index, repository) in repositories.enumerated() {
            let manifest = PluginManifest(
                schemaVersion: 1, id: "dev.alice.import-\(index)", name: "Independent plugin",
                version: "1.0.0", summary: "Independent distribution", author: "Alice",
                repository: URL(string: repository)!, minimumHostVersion: "0.2.0",
                actions: [.showMainWindow], templates: [])
            let source = directory.appendingPathComponent("Package-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try JSONEncoder().encode(manifest).write(to: source.appendingPathComponent("manifest.json"))
            let archive = try zip(source, files: ["manifest.json"])
            await store.importPackage(archive)
            #expect(store.errorMessage == nil)
            #expect(store.installed.first { $0.id == manifest.id }?.manifest == manifest)
            #expect(store.requestedPluginID == manifest.id)
        }
        let reloaded = PluginStore(directory: directory.appendingPathComponent("Installed"))
        #expect(reloaded.installed.count == 2)
    }

    @Test func catalogAcceptsIndependentReleasesAndRejectsOtherOrigins() throws {
        func entry(_ address: String) -> CatalogEntry {
            CatalogEntry(id: "dev.alice.plugin", name: "Independent plugin", version: "1.0.0",
                         summary: "Test", author: "Alice", downloadURL: URL(string: address)!,
                         sha256: String(repeating: "a", count: 64))
        }
        for repository in ["alice/independent-plugin", "tietiezhi-1216/untitled", "tietiezhi-1216/tietiezhi-tools"] {
            try entry("https://github.com/\(repository)/releases/download/v1.0.0/plugin.zip").validate()
        }
        for address in [
            "http://github.com/alice/plugin/releases/download/v1/plugin.zip",
            "https://github.com.evil.example/alice/plugin/releases/download/v1/plugin.zip",
            "https://user:secret@github.com/alice/plugin/releases/download/v1/plugin.zip",
            "https://github.com:8443/alice/plugin/releases/download/v1/plugin.zip",
            "https://github.com/alice/plugin/archive/refs/heads/main.zip",
            "https://github.com/alice/plugin/releases/download/v1/plugin.zip?unexpected=1",
            "https://github.com/alice/plugin/releases/download/v1/plugin.zip#fragment",
            "https://github.com/alice/plugin/releases/download/v1/plugin.sh",
        ] {
            #expect(throws: PluginError.self) { try entry(address).validate() }
        }
    }

    @Test func archiveRoundTripAndChecksum() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = manifest()
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: directory.appendingPathComponent("manifest.json"))
        let archive = try zip(directory, files: ["manifest.json"])
        let hash = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        #expect(try PluginArchive.read(archive, expectedSHA256: hash) == manifest)
        #expect(throws: PluginError.self) { try PluginArchive.read(archive, expectedSHA256: String(repeating: "0", count: 64)) }
    }

    @Test func rejectUnexpectedArchiveFilesAndInflatedManifest() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try JSONEncoder().encode(manifest()).write(to: directory.appendingPathComponent("manifest.json"))
        try Data("#!/bin/sh\necho unexpected".utf8).write(to: directory.appendingPathComponent("install.sh"))
        let unsafe = try zip(directory, files: ["manifest.json", "install.sh"])
        #expect(throws: PluginError.self) { try PluginArchive.read(unsafe) }
        try FileManager.default.removeItem(at: unsafe)
        try Data(repeating: 32, count: 300_000).write(to: directory.appendingPathComponent("manifest.json"))
        let inflated = try zip(directory, files: ["manifest.json"])
        #expect(throws: PluginError.self) { try PluginArchive.read(inflated) }
    }

    @Test func rejectTraversalAndUnsupportedManifests() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let child = directory.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: directory.appendingPathComponent("outside.txt"))
        try JSONEncoder().encode(manifest()).write(to: child.appendingPathComponent("manifest.json"))
        let archive = try zip(child, files: ["manifest.json", "../outside.txt"])
        #expect(throws: PluginError.self) { try PluginArchive.read(archive) }
        #expect(throws: PluginError.self) { try manifest(id: "../escape").validate() }
        #expect(throws: PluginError.self) { try manifest(minimumHostVersion: "99.0.0").validate() }
        #expect(Version("0.10.0")! > Version("0.9.9")!)
        #expect(Version("1.0") == nil)
    }

    @Test func restrictActionTargets() throws {
        #expect(throws: PluginError.self) { try ActionKind.openURL.validateTarget("file:///etc/passwd") }
        #expect(throws: PluginError.self) { try ActionKind.openURL.validateTarget("javascript:alert(1)") }
        #expect(throws: PluginError.self) { try ActionKind.openApplication.validateTarget("/bin/sh") }
        #expect(throws: PluginError.self) { try HotKey(keyCode: 128, modifiers: 0, key: "A").validate() }
        try ActionKind.openURL.validateTarget("https://example.com")
    }

    @Test func actionNamesFollowTheCurrentTarget() throws {
        var command = PluginCommand(action: .openApplication)
        #expect(command.title == "打开应用")
        command.target = "/Applications/Safari.app"
        #expect(command.title == "打开 Safari")
        command.target = "/Applications/Visual Studio Code.app"
        #expect(command.title == "打开 Visual Studio Code")

        command.action = .openURL
        command.target = "https://example.com/"
        #expect(command.title == "打开 example.com")
        command.target = "  https://example.com/work?view=team#today \n"
        #expect(command.title == "打开 example.com/work?view=team#today")

        command.action = .runShortcut
        command.target = " 下班 \n"
        #expect(command.title == "运行快捷指令：下班")
        command.action = .showMainWindow
        #expect(command.title == "显示主面板")
        command.target = ""
        try command.validate(allowedActions: [.showMainWindow])
    }

    @Test func shortcutWireFormatSeparatesKeyboardFromMouseAndRetainsOldIdentities() throws {
        let old = try JSONDecoder().decode(HotKey.self, from: Data(#"{"keyCode":3,"modifiers":0,"key":"F"}"#.utf8))
        let mouse = HotKey(mouseButton: 3)
        try old.validate(); try mouse.validate()
        #expect(old.identity == "3:0" && old.identity != mouse.identity)
        #expect(old.display == "F" && mouse.display == "鼠标侧键 1")
        let modified = HotKey(mouseButton: 4, modifiers: UInt32(shiftKey))
        try modified.validate()
        #expect(modified.display == "⇧鼠标侧键 2")
        try HotKey(keyCode: 0, modifiers: UInt32(shiftKey), key: "A").validate()
        let bytes = try JSONEncoder().encode(mouse)
        let fields = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Int])
        #expect(fields == ["mouseButton": 3, "modifiers": 0])
        #expect(try JSONDecoder().decode(HotKey.self, from: bytes) == mouse)
        for json in [#"{"keyCode":3,"key":"F","mouseButton":3,"modifiers":0}"#, #"{"modifiers":0}"#,
                     #"{"mouseButton":2,"modifiers":0}"#, #"{"mouseButton":32,"modifiers":0}"#, #"{"mouseButton":3,"modifiers":1}"#] {
            #expect(throws: PluginError.self) { try JSONDecoder().decode(HotKey.self, from: Data(json.utf8)).validate() }
        }
    }

    @Test @MainActor func pluginSelectsShortcutTypesWithoutErasingAnExistingUserBinding() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ordinary = HotKeyManager.Driver(register: { _, _ in {} })
        let store = PluginStore(directory: dir, ordinaryHotKeyDriver: ordinary)
        var plugin = PluginManifest(schemaVersion: 2, id: "com.example.allowed-bindings", name: "Test", version: "1.0.0",
            summary: "", author: "Test", repository: HostInfo.repository, minimumHostVersion: "0.13.29",
            actions: [.showMainWindow], templates: [], ui: PluginUIRegistry.legacyCommands, permissions: [])
        try store.installManifest(plugin)
        let command = PluginCommand(action: .showMainWindow, hotKey: .init(keyCode: 0, modifiers: 0, key: "A"))
        try store.saveCommand(command, pluginID: plugin.id)
        plugin.shortcutInputs = [.keyCombination]
        try store.installManifest(plugin)
        #expect(store.installed.first?.commands == [command] && store.hotKeyErrors[command.id] != nil)
        let reopened = PluginStore(directory: dir, ordinaryHotKeyDriver: ordinary)
        #expect(reopened.installed.first?.commands == [command] && reopened.hotKeyErrors[command.id] != nil)
        #expect(throws: PluginError.self) { try reopened.saveCommand(command, pluginID: plugin.id) }
        var cleared = command; cleared.hotKey = nil
        try reopened.saveCommand(cleared, pluginID: plugin.id)
        #expect(reopened.hotKeyErrors.isEmpty)
    }

    @Test @MainActor func recorderCapturesSingleKeyAndSideButtonOnMatchingRelease() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
        let recorder = ShortcutRecorder.RecorderButton()
        recorder.modifierKeyState = { _ in false } // The synthetic flags carry side information; ignore the user's physical keys.
        window.contentView = recorder
        defer { recorder.stopRecording(); window.orderOut(nil) }
        var recorded: [HotKey] = []; recorder.onRecord = { recorded.append($0) }
        func side(_ type: CGEventType, _ code: Int64) throws -> NSEvent {
            let e = try #require(CGEvent(source: nil)); e.type = type; e.flags = []
            e.setIntegerValueField(.mouseEventButtonNumber, value: code)
            return try #require(NSEvent(cgEvent: e))
        }
        func f8(_ down: Bool) throws -> NSEvent {
            let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: UInt16(kVK_F8), keyDown: down)); e.flags = []
            return try #require(NSEvent(cgEvent: e))
        }
        recorder.startRecording()
        #expect(recorder.consume(try f8(true)) && HotKeyRecordingSession.isRecording)
        #expect(recorded.isEmpty)
        #expect(recorder.consume(try f8(false)))
        #expect(recorded == [.init(keyCode: UInt32(kVK_F8), modifiers: 0, key: "F8")] && !HotKeyRecordingSession.isRecording)
        recorder.startRecording()
        #expect(!recorder.consume(try side(.otherMouseDown, 2)))
        #expect(recorder.consume(try side(.otherMouseDown, 4)))
        #expect(recorder.consume(try side(.otherMouseUp, 3)) && recorded.count == 1)
        #expect(recorder.consume(try side(.otherMouseUp, 4)))
        #expect(recorded.last == .init(mouseButton: 4) && !HotKeyRecordingSession.isRecording)
        recorder.allowedInputs = [.keyCombination]
        recorder.startRecording(); _ = recorder.consume(try f8(true)); _ = recorder.consume(try f8(false))
        #expect(recorded.count == 2 && HotKeyRecordingSession.isRecording)
        func right(_ down: Bool) throws -> NSEvent {
            let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: down))
            e.type = .flagsChanged; e.flags = down ? [.maskCommand, .init(rawValue: 16)] : []
            return try #require(NSEvent(cgEvent: e))
        }
        _ = recorder.consume(try right(true)); _ = recorder.consume(try right(false))
        #expect(recorded.count == 2 && HotKeyRecordingSession.isRecording) // Disallowed by plugin.
        recorder.allowedInputs = ShortcutInputKind.all
        _ = recorder.consume(try right(true)); #expect(recorded.count == 2)
        _ = recorder.consume(try right(false))
        #expect(recorded.last == .rightCommand && !HotKeyRecordingSession.isRecording)
        recorder.startRecording()
        _ = recorder.consume(try right(true))
        let c = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true)); c.flags = [.maskCommand]
        _ = recorder.consume(try #require(NSEvent(cgEvent: c))); _ = recorder.consume(try right(false))
        c.type = .keyUp; _ = recorder.consume(try #require(NSEvent(cgEvent: c)))
        #expect(recorded.last?.identity == "8:256" && recorded.count == 4 && !HotKeyRecordingSession.isRecording)
        recorder.stopRecording()

        recorder.allowedInputs = ShortcutInputKind.all
        recorder.startRecording()
        func rightControl(_ down: Bool) throws -> NSEvent {
            let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: UInt16(kVK_RightControl), keyDown: down))
            e.type = .flagsChanged; e.flags = down ? [.maskControl] : []
            return try #require(NSEvent(cgEvent: e))
        }
        _ = recorder.consume(try rightControl(true)); _ = recorder.consume(try rightControl(false))
        #expect(recorded.last == .rightControl && !HotKeyRecordingSession.isRecording)

        recorder.startRecording()
        _ = recorder.consume(try rightControl(true))
        let controlC = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true))
        controlC.type = .keyDown; controlC.flags = [.maskControl]
        _ = recorder.consume(try #require(NSEvent(cgEvent: controlC)))
        controlC.type = .keyUp; _ = recorder.consume(try #require(NSEvent(cgEvent: controlC)))
        _ = recorder.consume(try rightControl(false))
        #expect(recorded.last?.identity == "8:4096" && !HotKeyRecordingSession.isRecording)

        recorder.startRecording()
        func draggedSide(_ type: CGEventType) throws -> NSEvent {
            let e = try #require(CGEvent(source: nil)); e.type = type; e.flags = []
            e.setIntegerValueField(.mouseEventButtonNumber, value: 5)
            return try #require(NSEvent(cgEvent: e))
        }
        _ = recorder.consume(try draggedSide(.otherMouseDragged))
        _ = recorder.consume(try draggedSide(.otherMouseUp))
        #expect(recorded.last == .init(mouseButton: 5) && !HotKeyRecordingSession.isRecording)
    }

    @Test func legacyNamesAreIgnoredWithoutChangingBindings() throws {
        let original = PluginCommand(
            action: .openApplication, target: "/Applications/Safari.app",
            applicationBookmark: Data([1, 2, 3]),
            hotKey: HotKey(keyCode: 17, modifiers: UInt32(controlKey | optionKey), key: "T"),
            isEnabled: false
        )
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        legacy["title"] = "之前手动取的名字"
        let decoded = try JSONDecoder().decode(PluginCommand.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded == original)
        #expect(decoded.title == "打开 Safari")

        var edited = decoded
        edited.target = "/System/Applications/Notes.app"
        #expect(edited.title == "打开 Notes")
        #expect(edited.id == original.id)
        #expect(edited.hotKey == original.hotKey)
        #expect(edited.applicationBookmark == original.applicationBookmark)
        #expect(edited.isEnabled == original.isEnabled)
        let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(edited)) as? [String: Any])
        #expect(saved["title"] == nil)
    }

    @Test @MainActor func installConfigureUpdateDisableAndUninstall() async throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PluginStore(directory: directory)
        try store.installManifest(manifest())
        #expect(store.installed.count == 1)
        #expect(store.installed[0].commands.isEmpty)
        let command = PluginCommand(action: .showMainWindow)
        try store.saveCommand(command, pluginID: manifest().id)
        try store.installManifest(manifest(version: "1.1.0"))
        #expect(store.installed[0].commands == [command])
        #expect(store.installed[0].manifest.version == "1.1.0")
        #expect(throws: PluginError.self) { try store.installManifest(manifest(version: "1.0.0")) }
        store.setEnabled(false, pluginID: manifest().id)
        let reloaded = PluginStore(directory: directory)
        #expect(reloaded.installed.first?.isEnabled == false)
        #expect(reloaded.installed.first?.commands == [command])
        var executionCount = 0
        store.showMainWindow = { executionCount += 1 }
        await store.execute(command, pluginID: manifest().id)
        #expect(executionCount == 0)
        store.setEnabled(true, pluginID: manifest().id)
        await store.execute(command, pluginID: manifest().id)
        #expect(executionCount == 1)
        store.uninstall(manifest().id)
        #expect(store.installed.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test @MainActor func rejectDuplicateBindingsAndReleaseOnDisable() async throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PluginStore(directory: directory)
        try store.installManifest(manifest())
        let key = HotKey(keyCode: UInt32(kVK_F19), modifiers: UInt32(cmdKey | optionKey | controlKey | shiftKey), key: "F19")
        let first = PluginCommand(action: .showMainWindow, hotKey: key)
        try store.saveCommand(first, pluginID: manifest().id)
        #expect(store.hotKeyErrors.isEmpty)
        let second = PluginCommand(action: .showMainWindow, hotKey: key)
        #expect(throws: PluginError.self) { try store.saveCommand(second, pluginID: manifest().id) }
        #expect(store.installed[0].commands.count == 1)
        store.setEnabled(false, pluginID: manifest().id)
        let competitor = HotKeyManager()
        defer { competitor.clear() }
        try competitor.register(key) {}
        store.setEnabled(true, pluginID: manifest().id)
        #expect(store.hotKeyErrors[first.id] != nil)
        store.uninstall(manifest().id)
        #expect(store.hotKeyErrors.isEmpty)
    }

    @Test @MainActor func captureHotKeysAreNonexclusiveWithoutChangingSavedBindings() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let permissions = HostPermissionCenter(drivers: [])
        let hotKeys = RecordingHotKeys()
        let store = PluginStore(directory: directory, captureDirectory: directory.appendingPathComponent("Images"),
                                permissions: permissions, ordinaryHotKeyDriver: hotKeys.driver)
        let capture = PluginManifest(schemaVersion: 1, id: "dev.example.capture", name: "Capture Test",
                                     version: "1.0.0", summary: "Test", author: "Tests", repository: HostInfo.repository,
                                     minimumHostVersion: "0.2.0", actions: [.captureRegion, .pinSelection, .toggleCaptureHotKeys], templates: [])
        let panel = manifest()
        let regionKey = HotKey(keyCode: UInt32(kVK_ANSI_1), modifiers: UInt32(controlKey), key: "1")
        let pinCode = UInt32(kVK_ANSI_2)
        let pinKey = HotKey(keyCode: pinCode, modifiers: UInt32(controlKey), key: "2")
        let panelKey = HotKey(keyCode: UInt32(kVK_F19), modifiers: UInt32(cmdKey | optionKey | controlKey | shiftKey), key: "F19")
        let region = PluginCommand(action: .captureRegion, hotKey: regionKey)
        let pin = PluginCommand(action: .pinSelection, hotKey: pinKey)
        try store.installManifest(capture)
        try store.installManifest(panel)
        try store.saveCommand(region, pluginID: capture.id)
        try store.saveCommand(pin, pluginID: capture.id)
        try store.saveCommand(PluginCommand(action: .showMainWindow, hotKey: panelKey), pluginID: panel.id)

        let expected = [regionKey.identity: false, panelKey.identity: true]
        #expect(hotKeys.exclusivity == expected)
        #expect(store.matchesSelectionPinShortcut(keyCode: pinCode, modifiers: pinKey.modifiers, pluginID: capture.id))
        #expect(!store.matchesSelectionPinShortcut(keyCode: pinCode, modifiers: pinKey.modifiers, pluginID: panel.id))
        #expect(throws: PluginError.self) {
            try store.saveCommand(PluginCommand(action: .showMainWindow, hotKey: regionKey), pluginID: panel.id)
        }
        try await store.performScreenshot(.toggleCaptureHotKeys, pluginID: capture.id)
        #expect(hotKeys.exclusivity == [panelKey.identity: true])
        #expect(!store.matchesSelectionPinShortcut(keyCode: pinCode, modifiers: pinKey.modifiers, pluginID: capture.id))
        try await store.performScreenshot(.toggleCaptureHotKeys, pluginID: capture.id)
        #expect(hotKeys.exclusivity == expected)

        let reloadedHotKeys = RecordingHotKeys()
        let reloaded = PluginStore(directory: directory, captureDirectory: directory.appendingPathComponent("Images"),
                                   permissions: permissions, ordinaryHotKeyDriver: reloadedHotKeys.driver)
        #expect(reloaded.installed.first { $0.id == capture.id }?.commands == [region, pin])
        #expect(reloaded.matchesSelectionPinShortcut(keyCode: pinCode, modifiers: pinKey.modifiers, pluginID: capture.id))
        #expect(reloadedHotKeys.exclusivity == expected)
        reloaded.setEnabled(false, pluginID: capture.id)
        #expect(reloadedHotKeys.exclusivity == [panelKey.identity: true])
        #expect(!reloaded.matchesSelectionPinShortcut(keyCode: pinCode, modifiers: pinKey.modifiers, pluginID: capture.id))
    }

    @Test(arguments: [true, false]) @MainActor func nativeHotKeyEventDispatch(exclusive: Bool) throws {
        _ = NSApplication.shared
        let manager = HotKeyManager()
        defer { manager.clear() }
        var count = 0
        let key = HotKey(keyCode: UInt32(kVK_F19), modifiers: UInt32(cmdKey | optionKey | controlKey | shiftKey), key: "F19")
        try manager.register(key, exclusive: exclusive) { count += 1 }
        var event: EventRef?
        #expect(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event) == noErr)
        let hotKeyEvent = try #require(event)
        defer { ReleaseEvent(hotKeyEvent) }
        var identifier = EventHotKeyID(signature: 0x554E544C, id: 1)
        #expect(SetEventParameter(hotKeyEvent, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identifier) == noErr)
        #expect(SendEventToEventTarget(hotKeyEvent, GetApplicationEventTarget()) == noErr)
        #expect(count == 1)
    }

    @Test @MainActor func preserveUnreadableConfiguration() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("broken.json")
        let data = Data("not-json".utf8)
        try data.write(to: file)
        let store = PluginStore(directory: directory)
        #expect(store.errorMessage != nil)
        #expect(try Data(contentsOf: file) == data)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_NETWORK_TEST"] == "1"))
    @MainActor func downloadFromPublishedGitHubCatalog() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PluginStore(directory: directory)
        await store.refreshCatalog()
        #expect(store.catalogError == nil)
        #expect(!store.catalog.isEmpty)
        for entry in store.catalog {
            await store.install(entry)
            #expect(store.errorMessage == nil)
            let installed = try #require(store.installed.first { $0.id == entry.id })
            #expect(installed.manifest.version == entry.version)
            try store.uiRegistry.validate(installed.manifest)
        }
    }

    @Test @MainActor func nativePanelLayoutKeepsRegionsSeparate() async throws {
        let app = NSApplication.shared
        let originalAppearance = app.appearance
        defer { app.appearance = originalAppearance }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        for longText in [false, true] {
            let store = PluginStore(directory: directory.appendingPathComponent(longText ? "long" : "normal"))
            let plugin = PluginManifest(
                schemaVersion: 1, id: "com.untitled.layout", name: longText ? String(repeating: "长标题", count: 20) : "全局快捷键",
                version: "1.0.0", summary: longText ? String(repeating: "验证窄窗口中说明换行后仍然能看到全部操作。", count: 20) : "使用快捷键打开应用、打开网址或显示主面板。",
                author: "Tests", repository: HostInfo.repository, minimumHostVersion: "0.2.0",
                actions: [.showMainWindow, .openURL], templates: []
            )
            try store.installManifest(plugin)
            let command = PluginCommand(
                action: longText ? .openURL : .showMainWindow,
                target: longText ? "https://example.com/" + String(repeating: "very-long-path/", count: 20) : ""
            )
            try store.saveCommand(command, pluginID: plugin.id)
            let observation = PanelBoundsObservation()
            let root = ContentView(initialSelection: plugin.id)
                .environmentObject(store)
                .onPreferenceChange(PanelLayoutBoundsKey.self) { frames in
                    MainActor.assumeIsolated { observation.frames = frames }
                }
            let host = NSHostingView(rootView: root)
            let window = NSWindow(
                contentRect: NSRect(x: 100, y: 100, width: 1040, height: 720),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let nativeButtons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
            #expect(nativeButtons.count == 3)
            window.contentView = host
            defer { window.close() }

            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                app.appearance = NSAppearance(named: appearance)
                for size in [NSSize(width: 1040, height: 720), NSSize(width: 880, height: 580)] {
                    window.setContentSize(size)
                    Self.settleLayout(host, window: window)
                    let frames = observation.frames
                    let bounds = try #require(frames["panel.root"])
                    let sidebar = try #require(frames["panel.sidebar"])
                    let search = try #require(frames["store.sidebar.search"])
                    let navigation = try #require(frames["navigation.__store__"])
                    let header = try #require(frames["panel.header"])
                    let heading = try #require(frames["panel.heading"])
                    let title = try #require(frames["panel.title"])
                    let icon = try #require(frames["plugin.header.icon"])
                    let actions = try #require(frames["plugin.header.actions"])
                    let more = try #require(frames["plugin.header.more"])
                    let info = try #require(frames["plugin.header.info"])
                    let pluginToolbar = try #require(frames["plugin.toolbar"])
                    let row = try #require(frames["command.\(command.id.uuidString)"])
                    #expect(abs(bounds.width - host.bounds.width) < 1)
                    #expect(abs(bounds.height - host.bounds.height) < 1)
                    let settings = try #require(frames["sidebar.settings"])
                    #expect((199...261).contains(sidebar.width))
                    #expect(sidebar.contains(search) && sidebar.contains(settings))
                    #expect(search.maxY <= navigation.minY)
                    #expect(header.minX >= sidebar.maxX - 1)
                    #expect(header.contains(heading))
                    #expect(heading.contains(title))
                    #expect(heading.contains(icon))
                    #expect(abs(icon.width - PanelLayout.iconSize) < 1)
                    #expect(abs(icon.height - PanelLayout.iconSize) < 1)
                    #expect(icon.maxX + 15 <= title.minX)
                    #expect(frames["plugin.summary"] == nil)
                    #expect(header.height <= 100)
                    #expect(frames["plugin.header.enabled"] == nil)
                    #expect(heading.contains(actions))
                    #expect(actions.contains(more))
                    #expect(actions.contains(info))
                    #expect(abs(more.minX - info.maxX - PanelLayout.headerActionSpacing) < 1)
                    #expect(abs(more.midY - info.midY) < 1)
                    for button in [more, info] {
                        #expect(abs(button.width - PanelLayout.headerActionSize) < 1)
                        #expect(abs(button.height - PanelLayout.headerActionSize) < 1)
                    }
                    #expect(header.maxY <= pluginToolbar.minY + 1)
                    #expect(pluginToolbar.maxY <= row.minY + 1)
                    for region in [sidebar, search, navigation, header, heading, title, icon, actions, more, info, pluginToolbar, row, settings] {
                        #expect(bounds.contains(region), "Window \(bounds), region \(region)")
                    }
                    for (index, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
                        let button = try #require(window.standardWindowButton(kind))
                        #expect(button === nativeButtons[index])
                        #expect(button.window === window)
                    }
                }
            }
        }
    }

    @Test @MainActor func nativeToolbarOmitsSidebarToggleAndKeepsSidebarOpen() throws {
        _ = NSApplication.shared
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PluginStore(directory: directory)
        let controller = NSHostingController(rootView: ContentView().environmentObject(store))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 1040, height: 720))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.close() }
        Self.settleLayout(controller.view, window: window)

        let toolbar = try #require(window.toolbar)
        let itemSummary = toolbar.items.map { item in
            let viewDesc = item.view.map { "\(type(of: $0)) frame=\($0.frame)" } ?? "nil"
            return "\(item.itemIdentifier.rawValue) label='\(item.label)' tip='\(item.toolTip ?? "")' view=\(viewDesc)"
        }
        let toggleItems = toolbar.items.filter { $0.itemIdentifier == .toggleSidebar }
        #expect(toggleItems.isEmpty, "Unexpected system toggleSidebar items: \(itemSummary)")

        func collectButtons(in view: NSView) -> [NSButton] {
            var result: [NSButton] = []
            if let button = view as? NSButton { result.append(button) }
            for sub in view.subviews { result.append(contentsOf: collectButtons(in: sub)) }
            return result
        }
        let matchingItems = toolbar.items.filter { item in
            if item.label == "显示或隐藏边栏" || item.toolTip == "显示或隐藏边栏" { return true }
            if let view = item.view {
                return collectButtons(in: view).contains {
                    $0.accessibilityLabel() == "显示或隐藏边栏" || $0.toolTip == "显示或隐藏边栏"
                }
            }
            return false
        }
        #expect(matchingItems.isEmpty, "Expected no sidebar toggle button, got \(matchingItems.count): \(itemSummary)")
    }

    @Test @MainActor func reducedTransparencyUsesAnOpaqueSearchSurface() throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: Color.clear.frame(width: 110, height: 30)
            .modifier(PanelSearchSurface(reduceTransparency: true, compact: true))
            .frame(height: 80)
            .background(Color(nsColor: .magenta)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 110, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        Self.settleLayout(host, window: window)

        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let sample = try #require(bitmap.colorAt(x: bitmap.pixelsWide * 4 / 5, y: bitmap.pixelsHigh / 2))
        let pixel = try #require(sample.usingColorSpace(NSColorSpace.sRGB))
        #expect(pixel.alphaComponent > 0.99)
        #expect(abs(pixel.redComponent - pixel.greenComponent) < 0.10)
        #expect(abs(pixel.blueComponent - pixel.greenComponent) < 0.10)
    }

    @MainActor private static func settleLayout(_ host: NSView, window: NSWindow) {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

    @MainActor private final class PanelBoundsObservation {
        var frames: [String: CGRect] = [:]
    }

    @MainActor private final class RecordingHotKeys {
        private(set) var exclusivity: [String: Bool] = [:]

        var driver: HotKeyManager.Driver {
            .init(register: { [weak self] key, exclusive, _ in
                self?.exclusivity[key.identity] = exclusive
                return { [weak self] in _ = self?.exclusivity.removeValue(forKey: key.identity) }
            })
        }
    }

    private func manifest(id: String = "com.untitled.test", version: String = "1.0.0", minimumHostVersion: String = "0.2.0") -> PluginManifest {
        PluginManifest(schemaVersion: 1, id: id, name: "测试插件", version: version, summary: "Test", author: "Tests",
                       repository: HostInfo.repository, minimumHostVersion: minimumHostVersion,
                       actions: [.showMainWindow, .openURL], templates: [CommandTemplate(id: "panel", title: "主面板", action: .showMainWindow)])
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UntitledTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func zip(_ directory: URL, files: [String]) throws -> URL {
        let process = Process()
        let url = directory.appendingPathComponent("plugin.zip")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = directory
        process.arguments = ["-q", url.path] + files
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw PluginError.invalid("Failed to create test ZIP") }
        return url
    }
}
