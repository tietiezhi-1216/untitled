import AppKit
import Carbon
import IOKit.hidsystem
import UntitledPluginSDK

@MainActor protocol XiaomiRemoteKeyOutput {
    func perform(_ binding: XiaomiButtonBinding, for button: XiaomiRemoteButton)
    func pressVoiceShortcut(_ shortcut: XiaomiVoiceShortcut) -> Bool
    func releaseVoiceShortcut(_ shortcut: XiaomiVoiceShortcut)
}

@MainActor struct XiaomiRemoteSystemKeys: XiaomiRemoteKeyOutput {
    private let source = CGEventSource(stateID: .privateState)

    func perform(_ binding: XiaomiButtonBinding, for button: XiaomiRemoteButton) {
        switch binding.action {
        case .standard: performDefault(for: button)
        case .disabled: break
        case .shortcut:
            if let shortcut = binding.shortcut { send(shortcut) }
        case .volumeUp: mediaKey(NX_KEYTYPE_SOUND_UP)
        case .volumeDown: mediaKey(NX_KEYTYPE_SOUND_DOWN)
        case .mute: mediaKey(NX_KEYTYPE_MUTE)
        case .playPause: mediaKey(NX_KEYTYPE_PLAY)
        }
    }

    func pressVoiceShortcut(_ shortcut: XiaomiVoiceShortcut) -> Bool {
        guard let modifier = Self.modifier(for: shortcut),
              !CGEventSource.keyState(.hidSystemState, key: modifier.keyCode),
              let event = modifierEvent(modifier, pressed: true) else { return false }
        event.post(tap: .cghidEventTap)
        return true
    }

    func releaseVoiceShortcut(_ shortcut: XiaomiVoiceShortcut) {
        guard let modifier = Self.modifier(for: shortcut) else { return }
        modifierEvent(modifier, pressed: false)?.post(tap: .cghidEventTap)
    }

    private func performDefault(for button: XiaomiRemoteButton) {
        switch button {
        case .power: tap(kVK_Escape)
        case .up: tap(kVK_UpArrow)
        case .left: tap(kVK_LeftArrow)
        case .confirm: tap(kVK_Return)
        case .right: tap(kVK_RightArrow)
        case .down: tap(kVK_DownArrow)
        case .home: tap(kVK_F3, flags: .maskCommand)
        case .back: tap(kVK_Delete)
        case .menu: tap(110) // macOS virtual key for the contextual-menu key.
        case .tv: tap(kVK_Tab, flags: .maskCommand)
        case .volumeUp: mediaKey(NX_KEYTYPE_SOUND_UP)
        case .volumeDown: mediaKey(NX_KEYTYPE_SOUND_DOWN)
        case .voice: break
        }
    }

    private func send(_ shortcut: HotKey) {
        guard let code = shortcut.keyCode else { return }
        if shortcut.isStandaloneModifier {
            let modifier = shortcut.isRightCommand
                ? Self.modifier(for: .rightCommand)
                : Modifier(keyCode: CGKeyCode(kVK_RightControl), aggregate: .maskControl,
                           side: UInt64(NX_DEVICERCTLKEYMASK), otherSide: CGKeyCode(kVK_Control))
            guard let modifier, !CGEventSource.keyState(.hidSystemState, key: modifier.keyCode),
                  let down = modifierEvent(modifier, pressed: true),
                  let up = modifierEvent(modifier, pressed: false) else { return }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return
        }
        var flags: CGEventFlags = []
        if shortcut.modifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
        if shortcut.modifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
        if shortcut.modifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
        if shortcut.modifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
        tap(Int(code), flags: flags)
    }

    private func tap(_ code: Int, flags: CGEventFlags = []) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func mediaKey(_ key: Int32) {
        for phase in [0xA00, 0xB00] {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                               data1: Int(key) << 16 | phase, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private struct Modifier {
        let keyCode: CGKeyCode
        let aggregate: CGEventFlags
        var side: UInt64 = 0
        var otherSide: CGKeyCode?
    }

    private static func modifier(for shortcut: XiaomiVoiceShortcut) -> Modifier? {
        switch shortcut {
        case .none: nil
        case .function:
            .init(keyCode: CGKeyCode(kVK_Function), aggregate: .maskSecondaryFn)
        case .leftCommand:
            .init(keyCode: CGKeyCode(kVK_Command), aggregate: .maskCommand, side: UInt64(NX_DEVICELCMDKEYMASK),
                  otherSide: CGKeyCode(kVK_RightCommand))
        case .rightCommand:
            .init(keyCode: CGKeyCode(kVK_RightCommand), aggregate: .maskCommand, side: UInt64(NX_DEVICERCMDKEYMASK),
                  otherSide: CGKeyCode(kVK_Command))
        case .leftOption:
            .init(keyCode: CGKeyCode(kVK_Option), aggregate: .maskAlternate, side: UInt64(NX_DEVICELALTKEYMASK),
                  otherSide: CGKeyCode(kVK_RightOption))
        case .rightOption:
            .init(keyCode: CGKeyCode(kVK_RightOption), aggregate: .maskAlternate, side: UInt64(NX_DEVICERALTKEYMASK),
                  otherSide: CGKeyCode(kVK_Option))
        }
    }

    private func modifierEvent(_ modifier: Modifier, pressed: Bool) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: modifier.keyCode, keyDown: pressed) else { return nil }
        event.type = .flagsChanged
        var flags = CGEventSource.flagsState(.hidSystemState)
        let side = CGEventFlags(rawValue: modifier.side)
        if pressed {
            flags.formUnion(modifier.aggregate.union(side))
        } else {
            flags.subtract(side)
            if modifier.otherSide.map({ CGEventSource.keyState(.hidSystemState, key: $0) }) != true {
                flags.subtract(modifier.aggregate)
            }
        }
        event.flags = flags
        return event
    }
}
