import Foundation
import UntitledPluginSDK

enum XiaomiRemoteButton: String, CaseIterable, Identifiable {
    case power, voice, up, left, confirm, right, down, home, back, menu, tv, volumeUp, volumeDown

    var id: Self { self }

    var title: String {
        switch self {
        case .power: "电源"
        case .voice: "语音"
        case .up: "上"
        case .left: "左"
        case .confirm: "确定"
        case .right: "右"
        case .down: "下"
        case .home: "主页"
        case .back: "返回"
        case .menu: "菜单"
        case .tv: "TV"
        case .volumeUp: "音量加"
        case .volumeDown: "音量减"
        }
    }

    var symbol: String {
        switch self {
        case .power: "power"
        case .voice: "mic.fill"
        case .up: "chevron.up"
        case .left: "chevron.left"
        case .confirm: "checkmark"
        case .right: "chevron.right"
        case .down: "chevron.down"
        case .home: "house"
        case .back: "arrow.uturn.backward"
        case .menu: "line.3.horizontal"
        case .tv: "tv"
        case .volumeUp: "plus"
        case .volumeDown: "minus"
        }
    }

    var repeatsWhileHeld: Bool {
        switch self {
        case .up, .left, .right, .down, .back, .volumeUp, .volumeDown: true
        default: false
        }
    }

    // The 2 series exposes a keyboard application collection with report 1.
    // Its six-byte payload is three little-endian usages; macOS may prefix the report ID.
    static func buttons(reportID: UInt32, data: UnsafeBufferPointer<UInt8>) -> Set<Self>? {
        guard reportID == 1 else { return nil }
        let offset: Int
        switch data.count {
        case 6: offset = 0
        case 7 where data.first == 1: offset = 1
        default: return nil
        }
        var buttons: Set<Self> = []
        for index in stride(from: offset, to: data.count, by: 2) {
            let usage = UInt16(data[index]) | UInt16(data[index + 1]) << 8
            if let button = usages[usage] { buttons.insert(button) }
        }
        return buttons
    }

    private static let usages: [UInt16: Self] = [
        0x66: .power, 0x3E: .voice, 0x52: .up, 0x50: .left, 0x28: .confirm, 0x4F: .right, 0x51: .down,
        0x4A: .home, 0xF1: .back, 0x65: .menu, 0x35: .tv, 0x80: .volumeUp, 0x81: .volumeDown,
    ]
}

enum XiaomiButtonGesture: String, CaseIterable, Identifiable {
    case tap, doubleTap, hold
    var id: Self { self }

    var title: String {
        switch self {
        case .tap: "单击"
        case .doubleTap: "双击"
        case .hold: "长按"
        }
    }
}

enum XiaomiButtonAction: String, Codable, CaseIterable, Identifiable {
    case standard, disabled, shortcut, volumeUp, volumeDown, mute, playPause
    var id: Self { self }

    var title: String {
        switch self {
        case .standard: "默认动作"
        case .disabled: "无动作"
        case .shortcut: "键盘快捷键"
        case .volumeUp: "调高音量"
        case .volumeDown: "调低音量"
        case .mute: "切换静音"
        case .playPause: "播放或暂停"
        }
    }
}

struct XiaomiButtonBinding: Codable, Equatable {
    var action: XiaomiButtonAction
    var shortcut: HotKey? = nil

    var isConfigured: Bool {
        switch action {
        case .disabled: false
        case .shortcut: shortcut != nil
        default: true
        }
    }

    func validate() throws {
        if action == .shortcut {
            try shortcut?.validate(allowedInputs: ShortcutInputKind.keyboard)
        }
    }
}

struct XiaomiButtonBindings: Codable {
    var tap = XiaomiButtonBinding(action: .standard)
    var doubleTap = XiaomiButtonBinding(action: .disabled)
    var hold = XiaomiButtonBinding(action: .disabled)

    subscript(_ gesture: XiaomiButtonGesture) -> XiaomiButtonBinding {
        get {
            switch gesture {
            case .tap: tap
            case .doubleTap: doubleTap
            case .hold: hold
            }
        }
        set {
            switch gesture {
            case .tap: tap = newValue
            case .doubleTap: doubleTap = newValue
            case .hold: hold = newValue
            }
        }
    }
}

enum XiaomiVoiceShortcut: String, Codable, CaseIterable, Identifiable {
    case none, function, leftCommand, rightCommand, leftOption, rightOption
    var id: Self { self }

    var title: String {
        switch self {
        case .none: "仅收音"
        case .function: "Fn / 地球键"
        case .leftCommand: "左 Command"
        case .rightCommand: "右 Command"
        case .leftOption: "左 Option"
        case .rightOption: "右 Option"
        }
    }
}

struct XiaomiRemotePreferences: Codable {
    var mappingEnabled = false
    var voiceShortcut: XiaomiVoiceShortcut = .none
    var buttons: [String: XiaomiButtonBindings] = [:]

    subscript(_ button: XiaomiRemoteButton) -> XiaomiButtonBindings {
        get { buttons[button.rawValue] ?? .init() }
        set { buttons[button.rawValue] = newValue }
    }

    func validate() throws {
        for button in XiaomiRemoteButton.allCases where button != .voice {
            for gesture in XiaomiButtonGesture.allCases {
                try self[button][gesture].validate()
            }
        }
    }
}
