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
        case 2, 4, 6: offset = 0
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

    static var keyboardUsages: [UInt16] { usages.keys.sorted() }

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
    case preset, pointer, openApplication, focus, scroll, phrase, sequence, longRecording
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
        case .preset: "键盘与系统操作"
        case .pointer: "鼠标"
        case .scroll: "翻页与滚动"
        case .openApplication: "打开应用"
        case .focus: "聚焦输入框"
        case .phrase: "输入常用语"
        case .sequence: "组合动作"
        case .longRecording: "开始或结束实验性开麦"
        }
    }
}

struct XiaomiButtonBinding: Codable, Equatable {
    var action: XiaomiButtonAction
    var shortcut: HotKey? = nil
    var preset: String?
    var pointer: XiaomiPointerAction?
    var scroll: XiaomiScrollAction?
    var distance: Int?
    var application: String?
    var afterOpen: XiaomiAppLaunchAction?
    var phrase: String?
    var steps: [XiaomiButtonBinding]?

    var isConfigured: Bool {
        switch action {
        case .disabled: false
        case .shortcut: shortcut != nil
        case .openApplication: application?.isEmpty == false
        case .phrase: phrase?.isEmpty == false
        case .sequence: steps?.isEmpty == false
        default: true
        }
    }

    func validate() throws {
        guard (steps?.count ?? 0) <= 12, (phrase?.utf8.count ?? 0) <= 2048,
              (application?.utf8.count ?? 0) <= 255,
              (1...1000).contains(distance ?? 30), steps?.contains(where: { $0.action == .sequence || $0.steps != nil }) != true,
              preset.map({ XiaomiKeyPreset.byID[$0] != nil }) ?? true else {
            throw PluginError.invalid("该按键动作超出支持范围。")
        }
        for step in steps ?? [] { try step.validate() }
        if action == .shortcut || afterOpen == .shortcut {
            try shortcut?.validate(allowedInputs: ShortcutInputKind.keyboard)
        }
    }
}

enum XiaomiHoldMode: String, CaseIterable, Codable {
    case automatic = "默认", once = "只执行一次", repeatTap = "重复单击动作", repeatLong = "重复长按动作"
    case holdTap = "保持单击快捷键", holdLong = "保持长按快捷键"
}

struct XiaomiButtonBindings: Codable {
    var heldMode: XiaomiHoldMode?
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
    case none, function, functionTap, leftCommand, rightCommand, leftOption, rightOption
    var id: Self { self }

    var title: String {
        switch self {
        case .none: "仅收音"
        case .function: "按住 Fn / 地球键"
        case .functionTap: "点按 Fn 开始和结束（Typeless）"
        case .leftCommand: "左 Command"
        case .rightCommand: "右 Command"
        case .leftOption: "左 Option"
        case .rightOption: "右 Option"
        }
    }
}

struct XiaomiRemotePreferences: Codable {
    var mappingEnabled = false
    var voiceShortcut: XiaomiVoiceShortcut = .function
    var buttons: [String: XiaomiButtonBindings] = [:]

    var voiceInputSource: String?
    var voiceKeyMonitoring: Bool?
    var reconnectAfterLoss: Bool?
    var showFeedback: Bool?
    var rememberedDevices: [XiaomiRememberedDevice]?
    var profiles: [XiaomiMappingProfile]?
    var selectedProfile: UUID?
    var automaticProfiles: Bool?
    var applicationRules: [String: XiaomiApplicationRule]?
    var outputUID: String?
    var gain: Double?
    var microphoneUID: String?
    var doubleTapMilliseconds: Int?
    var longPressMilliseconds: Int?
    var experimentalOpen: Bool?
    var library: [XiaomiNamedAction]?

    func mappings(for button: XiaomiRemoteButton, profile: UUID?) -> XiaomiButtonBindings {
        guard let profile, let entry = profiles?.first(where: { $0.id == profile }) else { return self[button] }
        return entry.buttons[button.rawValue] ?? .init()
    }

    func activeProfile(application: String?) -> UUID? {
        guard automaticProfiles == true else { return selectedProfile }
        guard let application else { return nil }
        return profiles?.first { $0.applications.contains(application) }?.id
    }

    subscript(_ button: XiaomiRemoteButton) -> XiaomiButtonBindings {
        get { buttons[button.rawValue] ?? .init() }
        set { buttons[button.rawValue] = newValue }
    }

    func validate() throws {
        guard (0...2).contains(gain ?? 1), (profiles?.count ?? 0) <= 32, (rememberedDevices?.count ?? 0) <= 12,
              (library?.count ?? 0) <= 100, (applicationRules?.count ?? 0) <= 100,
              Set((profiles ?? []).map(\.id)).count == (profiles?.count ?? 0),
              selectedProfile.map({ id in profiles?.contains { $0.id == id } == true }) ?? true else {
            throw PluginError.invalid("遥控器方案或音量设置无效。")
        }
        guard (150...600).contains(doubleTapMilliseconds ?? 300), (300...1500).contains(longPressMilliseconds ?? 550) else {
            throw PluginError.invalid("双击或长按的判定时间无效。")
        }
        for rule in (applicationRules ?? [:]).values {
            guard [rule.scrollX, rule.scrollY].compactMap({ $0 }).allSatisfy({ (0...1).contains($0) }) else {
                throw PluginError.invalid("翻页位置无效。")
            }
        }
        for entry in library ?? [] { try entry.binding.validate() }
        for profile in profiles ?? [] {
            guard !profile.name.isEmpty, profile.name.count <= 80, profile.applications.count <= 64 else {
                throw PluginError.invalid("遥控器方案名称或应用列表无效。")
            }
            for button in XiaomiRemoteButton.allCases where button != .voice {
                for gesture in XiaomiButtonGesture.allCases { try mappings(for: button, profile: profile.id)[gesture].validate() }
            }
        }
        for button in XiaomiRemoteButton.allCases where button != .voice {
            for gesture in XiaomiButtonGesture.allCases {
                try self[button][gesture].validate()
            }
        }
    }
}
