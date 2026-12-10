import AppKit
import Carbon
import Testing
import UntitledCore
@testable import UntitledCore
@testable import UntitledFeatureCapture
@testable import UntitledFeatureSharing
@testable import UntitledFeatureSpeech
@testable import UntitledComposition

@Suite(.serialized)
struct CaptureWorkflowTests {
    @Test @MainActor func deniedNewRecordingDoesNotConstructScreenshotController() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drivers = FeatureID.screenshot.requiredPermissions.map { permission in
            HostPermissionDriver(descriptor: .init(id: permission, title: "测试", summary: "测试", symbol: "lock"),
                                 status: { .notGranted }, request: {}, openSettings: {})
        }
        var constructions = 0
        let capture = CaptureFeature(
            directory: folder.appendingPathComponent("Images"),
            usesLiveHistory: false,
            usesLiveMouseRouting: false,
            factory: { directory in
                constructions += 1
                return ScreenshotController(directory: directory)
            }
        )
        let store = AppModules.makeStore(
            modules: AppModules(capture: capture, sharing: PeripheralSharingFeature(isolated: true)),
            directory: folder.appendingPathComponent("App"),
            permissions: HostPermissionCenter(drivers: drivers),
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )
        await #expect(throws: HostPermissionError.self) {
            try await capture.perform(.captureRecording, in: store)
        }
        #expect(constructions == 0 && store.permissions.pendingRequest?.featureID == .screenshot)
    }

    @Test @MainActor func captureUsesSharedGlobalRegistrationAndKeepsKeyboardPinLocal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureRouting-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drivers = FeatureID.screenshot.requiredPermissions.map { permission in
            HostPermissionDriver(descriptor: .init(id: permission, title: "Test", summary: "Test", symbol: "lock"),
                                 status: { .notGranted }, request: {}, openSettings: {})
        }
        var registrations: [String: Bool] = [:]
        let capture = CaptureFeature(
            directory: folder.appendingPathComponent("Capture"),
            usesLiveHistory: false,
            usesLiveMouseRouting: false
        )
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([capture]),
            directory: folder,
            permissions: HostPermissionCenter(drivers: drivers),
            ordinaryHotKeyDriver: .init(register: { key, exclusive, _ in
                registrations[key.identity] = exclusive
                return { _ = registrations.removeValue(forKey: key.identity) }
            })
        )
        let regionKey = try #require(store.commands(for: .screenshot).first { $0.action == .captureRegion }?.hotKey)
        let restoreKey = try #require(store.commands(for: .screenshot).first { $0.action == .restorePin }?.hotKey)
        let originalPinKey = try #require(store.commands(for: .screenshot).first { $0.action == .pinSelection }?.hotKey)
        let originalPinKeyCode = try #require(originalPinKey.keyCode)
        #expect(registrations == [regionKey.identity: false, restoreKey.identity: false])
        #expect(store.matchesWindowShortcut(keyCode: originalPinKeyCode, modifiers: originalPinKey.modifiers, action: .pinSelection, feature: .screenshot))

        var pin = try #require(store.commands(for: .screenshot).first { $0.action == .pinSelection })
        pin.hotKey = HotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), key: "P")
        try store.updateCommand(pin)
        #expect(!store.matchesWindowShortcut(keyCode: originalPinKeyCode, modifiers: originalPinKey.modifiers, action: .pinSelection, feature: .screenshot))
        #expect(store.matchesWindowShortcut(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), action: .pinSelection, feature: .screenshot))
        #expect(registrations == [regionKey.identity: false, restoreKey.identity: false])
        store.setHotKeysPaused(true)
        #expect(registrations.isEmpty)
        #expect(!store.matchesWindowShortcut(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), action: .pinSelection, feature: .screenshot))
    }
    @Test @MainActor func localBindingsAreScopedAndClearedBindingsPersist() throws {
        let name = "CaptureShortcutsTest-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = CaptureShortcutSettings(defaults: defaults)
        #expect(settings.action(keyCode: 49, modifiers: 0, scope: .editor) == .hideToolbar)
        #expect(settings.action(keyCode: 49, modifiers: 0, scope: .pin) == .pinAnnotate)
        #expect(settings.binding(.redo)?.identity == "16:256")
        #expect(settings.binding(.clearMarks)?.identity == "6:768")
        #expect(throws: PluginError.self) { try settings.set(CaptureShortcutAction.copy.defaultKey, for: .save) }
        try settings.set(nil, for: .copy)
        #expect(CaptureShortcutSettings(defaults: defaults).binding(.copy) == nil)
        settings.restoreDefaults()
        #expect(settings.binding(.copy) == CaptureShortcutAction.copy.defaultKey)
        for scope in [CaptureShortcutScope.editor, .pin] {
            let keys = CaptureShortcutAction.allCases.filter { $0.scopes.contains(scope) }.compactMap { settings.binding($0)?.identity }
            #expect(Set(keys).count == keys.count)
        }
    }
    @Test @MainActor func allLegacyGroupsLoadAndClosedPinsRestoreFromNewestToOldest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PinTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try #require(CaptureImage.context(width: 100, height: 80).makeImage())
        let manager = CapturePinManager(directory: folder, displaysWindows: false)
        let newest = try manager.create(image, text: "legacy")
        let older = try manager.create(image)
        let open = try manager.create(image)
        manager.toggleAll()
        #expect(manager.records.allSatisfy { $0.isOpen })
        manager.close(older)
        manager.close(newest)
        manager.toggle(newest, \.locked)
        manager.toggle(newest, \.clickThrough)
        let file = folder.appendingPathComponent("pins.json")
        var oldArchive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var rows = try #require(oldArchive["records"] as? [[String: Any]])
        let work = UUID().uuidString
        rows[0]["groupID"] = work
        rows[2]["groupID"] = work
        let firstClosedAt = try #require(rows[0]["closedAt"] as? Double)
        rows[1]["closedAt"] = firstClosedAt - 60
        oldArchive["records"] = rows
        var groups = try #require(oldArchive["groups"] as? [[String: Any]])
        groups.append(["id": work, "name": "工作"])
        oldArchive["groups"] = groups
        try JSONSerialization.data(withJSONObject: oldArchive).write(to: file, options: .atomic)

        let restored = CapturePinManager(directory: folder, displaysWindows: false)
        #expect(restored.records.map(\.id) == [newest, older, open])
        #expect(restored.record(open)?.isOpen == true)
        #expect(restored.record(newest)?.locked == true && restored.record(newest)?.clickThrough == true)
        #expect(restored.record(newest)?.text == "legacy")
        let oldClosedAt = restored.record(older)?.closedAt
        restored.close(older)
        #expect(restored.record(older)?.closedAt == oldClosedAt)
        restored.restoreLastClosed()
        #expect(restored.record(newest)?.isOpen == true && restored.record(older)?.isOpen == false)
        restored.restoreLastClosed()
        #expect(restored.record(older)?.isOpen == true)
        restored.restoreLastClosed()
        restored.deactivate()

        let reopened = CapturePinManager(directory: folder, displaysWindows: false)
        #expect(reopened.records.count == 3 && reopened.records.allSatisfy { $0.isOpen })
        let png = try CaptureImage.png(image)
        for pin in reopened.records { #expect(try Data(contentsOf: reopened.url(pin)) == png) }
    }
    @Test @MainActor func markMovementClearAndSpotlightAreUndoableAndExported() throws {
        let context = try CaptureImage.context(width: 200, height: 120)
        context.setFillColor(NSColor.white.cgColor); context.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let document = CaptureDocument(image: try #require(context.makeImage()))
        document.add(CaptureMark(tool: .cover, points: [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 30)], color: .black, width: 2))
        document.moveMark(at: 0, by: CGSize(width: 50, height: 0))
        #expect(NSBitmapImageRep(cgImage: document.image).colorAt(x: 20, y: 20)!.brightnessComponent > 0.95)
        #expect(NSBitmapImageRep(cgImage: document.image).colorAt(x: 70, y: 20)!.brightnessComponent < 0.05)
        document.clearMarks(); #expect(document.marks.isEmpty)
        document.undo(); #expect(document.marks.count == 1)
        document.removeMark(at: 0); document.undo(); #expect(document.marks.count == 1)
        document.clearMarks()
        document.add(CaptureMark(tool: .spotlight, points: [CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 50)], color: .red, width: 2))
        let pixels = NSBitmapImageRep(cgImage: document.image)
        #expect(pixels.colorAt(x: 20, y: 20)!.brightnessComponent > 0.95)
        #expect(pixels.colorAt(x: 100, y: 90)!.brightnessComponent < 0.6)
    }
    @Test func redactionMapsVisionCoordinatesAndDoesNotMarkOrdinaryText() throws {
        let text = CaptureText(lines: [RecognizedLine(text: "hello@example.com", rect: CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.1)),
            RecognizedLine(text: "Ordinary text", rect: CGRect(x: 0.1, y: 0.3, width: 0.5, height: 0.1))], codes: [])
        let regions = CaptureRecognition.sensitiveTextRegions(text, size: CGSize(width: 1000, height: 500))
        #expect(regions.count == 1)
        let rect = try #require(regions.first)
        #expect(rect.minX == 96 && abs(rect.minY - 96) < 0.01)
        #expect(rect.width == 408 && abs(rect.height - 58) < 0.01)
        let memory = CaptureRegionMemory(displayID: 1, rect: CGRect(x: 90, y: 10, width: 40, height: 40))
        #expect(try memory.clamped(to: CGSize(width: 100, height: 100)) == CGRect(x: 90, y: 10, width: 10, height: 40))
        #expect(throws: PluginError.self) { try memory.clamped(to: CGSize(width: 50, height: 50)) }
    }
}
