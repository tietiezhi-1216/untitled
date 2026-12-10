import AppKit
import Testing
@testable import UntitledFeatureCapture

@Suite(.serialized) @MainActor
struct CapturePixelPickerTests {
    @Test func hoverCopiesTheCurrentPixelAndRemembersTheSelectedFormat() throws {
        let fixture = try Fixture()
        defer { fixture.close() }

        try fixture.move(to: CGPoint(x: 50.25, y: 43.75))
        #expect(!fixture.view.session.hasSelection && !fixture.picker.isHidden)
        #expect(fixture.picker.value == "#0485F7")
        try fixture.sendKey(8, "c")
        #expect(fixture.pasteboard.string(forType: .string) == "#0485F7")
        #expect(fixture.picker.feedback == .color && !fixture.view.session.stopped)

        try fixture.tapShift()
        #expect(fixture.picker.value == "rgb(4, 133, 247)")
        #expect(fixture.picker.feedback == nil)
        try fixture.move(to: CGPoint(x: 50, y: 240))
        try fixture.sendKey(8, "c")
        #expect(fixture.picker.value == "rgb(24, 70, 32)")
        #expect(fixture.pasteboard.string(forType: .string) == fixture.picker.value)
        let nextSession = CaptureSelectionSession(image: fixture.view.image, allowsAnnotations: true, defaults: fixture.defaults)
        #expect(nextSession.pixelColorFormat == .rgb)

        fixture.view.displayRects = [CGRect(x: 0, y: 0, width: 180, height: 300),
                                     CGRect(x: 220, y: 0, width: 180, height: 300)]
        try fixture.move(to: CGPoint(x: 200, y: 140))
        #expect(fixture.picker.isHidden)
        try fixture.sendKey(8, "c")
        #expect(fixture.pasteboard.string(forType: .string) == "rgb(24, 70, 32)")
    }

    @Test func optionShowsAPixelGridWithinTheDisplayAndCoordinatesStillCopy() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.move(to: CGPoint(x: 398.75, y: 298.5))
        let compact = fixture.picker.frame
        #expect(fixture.view.bounds.contains(compact))
        #expect(!compact.contains(CGPoint(x: 398.75, y: 298.5)))

        try fixture.modifier(58, flags: .option)
        #expect(fixture.picker.frame.height > compact.height)
        #expect(fixture.view.bounds.contains(fixture.picker.frame))
        try fixture.tapShift(whileHolding: .option)
        #expect(fixture.picker.value == "rgb(223, 16, 71)")
        try fixture.sendKey(8, "c", flags: .option)
        #expect(fixture.pasteboard.string(forType: .string) == "797, 597")
        #expect(fixture.picker.feedback == .coordinates)
        fixture.view.prepareForHandoff()
        #expect(fixture.picker.isHidden && fixture.picker.value == nil)
    }

    @Test func shiftDragAndShiftCDoNotSwitchFormatAndCommandCCopiesTheSelection() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let start = CGPoint(x: 30, y: 40), end = CGPoint(x: 180, y: 150)
        try fixture.move(to: start)
        try fixture.modifier(56, flags: .shift)
        try fixture.mouse(.leftMouseDown, at: start, flags: .shift)
        try fixture.mouse(.leftMouseDragged, at: end, flags: .shift)
        try fixture.mouse(.leftMouseUp, at: end, flags: .shift)
        try fixture.modifier(56, flags: [])
        #expect(fixture.view.session.hasSelection && fixture.view.session.pixelColorFormat == .hex)
        #expect(fixture.view.selected?.width == fixture.view.selected?.height)
        try fixture.move(to: CGPoint(x: 80, y: 90))

        let monitor = CaptureShortcutMonitor.MonitorView()
        monitor.scope = .selection
        fixture.view.addSubview(monitor)
        defer { monitor.removeFromSuperview() }
        var shortcuts: [CaptureShortcutAction] = []
        monitor.handle = { [view = fixture.view] action in
            shortcuts.append(action)
            if action == .copyColor { view.session.perform(action) }
        }
        #expect(monitor.process(try fixture.key(8, "c")) == nil)
        #expect(fixture.pasteboard.string(forType: .string) == "#0485F7")
        try fixture.modifier(56, flags: .shift)
        #expect(monitor.process(try fixture.key(8, "C", flags: .shift)) == nil)
        try fixture.modifier(56, flags: [])
        #expect(shortcuts == [.copyColor, .ocr])
        #expect(fixture.view.session.pixelColorFormat == .hex)

        monitor.removeFromSuperview()
        try fixture.sendKey(8, "c", flags: .command)
        #expect(fixture.view.postAction == .copy)
    }

    @MainActor private final class Fixture {
        let domain = "CapturePixelPicker-" + UUID().uuidString
        let defaults: UserDefaults
        let pasteboard = NSPasteboard.withUniqueName()
        let panel: CaptureSelectionPanel
        let view: CaptureSelectionView
        let picker: CapturePixelPickerView

        init() throws {
            _ = NSApplication.shared
            defaults = try #require(UserDefaults(suiteName: domain))
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let image = try CaptureImage.context(width: 800, height: 600, colorSpace: space)
            for (red, green, blue, rect) in [
                (4, 133, 247, CGRect(x: 0, y: 300, width: 400, height: 300)),
                (24, 70, 32, CGRect(x: 0, y: 0, width: 400, height: 300)),
                (223, 16, 71, CGRect(x: 400, y: 0, width: 400, height: 600))
            ] {
                let components = [CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, 1]
                image.setFillColor(try #require(CGColor(colorSpace: space, components: components)))
                image.fill(rect)
            }
            view = CaptureSelectionView(image: try #require(image.makeImage()), allowsShapes: true,
                                        sessionDefaults: defaults, pixelPasteboard: pasteboard)
            picker = try #require(view.subviews.compactMap { $0 as? CapturePixelPickerView }.first)
            panel = CaptureSelectionPanel(contentRect: CGRect(x: 80, y: 80, width: 400, height: 300),
                                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = view
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(view)
        }

        func move(to point: CGPoint) throws {
            try mouse(.mouseMoved, at: point)
        }

        func mouse(_ type: NSEvent.EventType, at point: CGPoint, flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            switch type {
            case .mouseMoved: view.mouseMoved(with: event)
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            case .leftMouseUp: view.mouseUp(with: event)
            default: Issue.record("Unexpected mouse event")
            }
        }

        func key(_ code: UInt16, _ characters: String = "", flags: NSEvent.ModifierFlags = [],
                 type: NSEvent.EventType = .keyDown) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code))
        }

        func sendKey(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) throws {
            NSApplication.shared.sendEvent(try key(code, characters, flags: flags))
        }

        func modifier(_ code: UInt16, flags: NSEvent.ModifierFlags) throws {
            NSApplication.shared.sendEvent(try key(code, flags: flags, type: .flagsChanged))
        }

        func tapShift(whileHolding flags: NSEvent.ModifierFlags = []) throws {
            try modifier(56, flags: flags.union(.shift))
            try modifier(56, flags: flags)
        }

        func close() {
            view.cancelRefresh()
            panel.close()
            panel.contentView = nil
            defaults.removePersistentDomain(forName: domain)
            pasteboard.releaseGlobally()
        }
    }
}
