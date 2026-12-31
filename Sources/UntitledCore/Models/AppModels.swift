import Foundation

package enum HostInfo {
    package static let name = "Untitled"
    package static let version = "0.1.15"
    package static let bundleIdentifier = "com.untitled.app"
    package static let repository = URL(string: "https://github.com/tietiezhi-1216/untitled")!
}

package extension Notification.Name {
    static let untitledAudioCaptureWillStart = Notification.Name("com.untitled.app.audioCaptureWillStart")
    static let untitledAudioCaptureDidEnd = Notification.Name("com.untitled.app.audioCaptureDidEnd")
}

package enum PluginError: LocalizedError {
    case invalid(String)
    case network(String)

    package var errorDescription: String? {
        switch self {
        case .invalid(let message), .network(let message): message
        }
    }
}

package typealias AppError = PluginError

package struct Version: Comparable, Sendable {
    private let parts: [Int]

    package init?(_ string: String) {
        let components = string.split(separator: ".", omittingEmptySubsequences: false)
        guard !components.isEmpty else { return nil }
        var values: [Int] = []
        for component in components {
            guard !component.isEmpty, component.allSatisfy(\.isNumber), let value = Int(component) else { return nil }
            values.append(value)
        }
        parts = values
    }

    package static func < (lhs: Version, rhs: Version) -> Bool {
        let count = max(lhs.parts.count, rhs.parts.count)
        for index in 0..<count {
            let left = index < lhs.parts.count ? lhs.parts[index] : 0
            let right = index < rhs.parts.count ? rhs.parts[index] : 0
            if left != right { return left < right }
        }
        return false
    }
}

/// Built-in functional modules shipped directly inside Untitled.
package enum FeatureID: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case screenshot = "com.untitled.screenshot"
    case speech = "com.untitled.doubao-speech-input"
    case peripheralSharing = "com.untitled.peripheral-sharing"
    case wirelessMic = "com.untitled.wireless-microphone"
    case proxy = "com.untitled.sing-box"
    case music = "com.untitled.music"
    case shortcuts = "com.untitled.global-shortcuts"

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .screenshot: "截图与录屏"
        case .speech: "语音听写"
        case .peripheralSharing: "外设共享"
        case .wirelessMic: "无线麦"
        case .proxy: "网络代理"
        case .music: "音乐"
        case .shortcuts: "快捷指令"
        }
    }

    package var shortTitle: String {
        switch self {
        case .screenshot: "截图"
        case .speech: "听写"
        case .peripheralSharing: "共享"
        case .wirelessMic: "无线麦"
        case .proxy: "代理"
        case .music: "音乐"
        case .shortcuts: "快捷键"
        }
    }

    package var subtitle: String {
        switch self {
        case .screenshot: "区域截图、长截图、录屏、贴图与文字识别"
        case .speech: "实时语音输入、悬浮听写条与识别历史"
        case .peripheralSharing: "多台 Mac 间低延迟共享键鼠、剪贴板与音频"
        case .wirelessMic: "小米蓝牙遥控器语音采集与虚拟麦克风"
        case .proxy: "sing-box 代理内核、节点延迟与局域网共享"
        case .music: "导入洛雪音源、搜索歌曲和歌单、查看历史与收藏"
        case .shortcuts: "全局热键快速启动应用、网址与系统快捷指令"
        }
    }

    package var symbol: String {
        switch self {
        case .screenshot: "viewfinder"
        case .speech: "waveform"
        case .peripheralSharing: "display.2"
        case .wirelessMic: "mic.badge.plus"
        case .proxy: "network"
        case .music: "music.note"
        case .shortcuts: "command"
        }
    }

    package var defaultEnabled: Bool {
        switch self {
        case .screenshot, .speech, .shortcuts: true
        case .peripheralSharing, .wirelessMic, .proxy, .music: false
        }
    }

    package var requiredPermissions: [HostPermissionID] {
        switch self {
        case .screenshot: [.screenRecording, .accessibility, .microphone, .camera]
        case .speech: [.microphone, .accessibility]
        case .peripheralSharing: [.accessibility, .microphone]
        case .wirelessMic: [.bluetooth, .inputMonitoring, .accessibility, .microphone]
        case .proxy: [.systemProxy]
        case .music: []
        case .shortcuts: [.accessibility]
        }
    }

    package var allowedShortcutInputs: Set<ShortcutInputKind> {
        switch self {
        case .speech: ShortcutInputKind.all
        case .screenshot, .peripheralSharing, .wirelessMic, .proxy, .shortcuts: ShortcutInputKind.all
        case .music: []
        }
    }
}

package struct ActionPresentation: Equatable, Sendable {
    package var title: String
    package var symbol: String
    package var detail: String
    package var bindingHelp: String?

    package init(title: String, symbol: String, detail: String = "", bindingHelp: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.bindingHelp = bindingHelp
    }
}

package typealias PluginActionPresentation = ActionPresentation

package struct ActionKind: RawRepresentable, Hashable, Codable, Sendable {
    package let rawValue: String

    package init(rawValue: String) { self.rawValue = rawValue }

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard !value.isEmpty else { throw PluginError.invalid("操作标识不能为空。") }
        rawValue = value
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    package static let openApplication = Self(rawValue: "openApplication")
    package static let openURL = Self(rawValue: "openURL")
    package static let runShortcut = Self(rawValue: "runShortcut")
    package static let showMainWindow = Self(rawValue: "showMainWindow")

    package static let hostPresentation: [ActionKind: ActionPresentation] = [
        .openApplication: .init(title: "打开应用", symbol: "app.badge"),
        .openURL: .init(title: "打开网址", symbol: "safari"),
        .runShortcut: .init(title: "运行快捷指令", symbol: "bolt.horizontal.circle"),
        .showMainWindow: .init(title: "显示主窗口", symbol: "macwindow"),
    ]

    package var needsTarget: Bool {
        self == .openApplication || self == .openURL || self == .runShortcut
    }

    package var canBindCommand: Bool { true }

    package func validateTarget(_ target: String) throws {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .openApplication:
            guard !trimmed.isEmpty, trimmed.hasPrefix("/"), trimmed.hasSuffix(".app") else {
                throw PluginError.invalid("请选择一个有效的 macOS 应用程序（.app）。")
            }
        case .openURL:
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else {
                throw PluginError.invalid("请输入有效的 http:// 或 https:// 网址。")
            }
        case .runShortcut:
            guard !trimmed.isEmpty, trimmed.count <= 120 else {
                throw PluginError.invalid("请输入「快捷指令」中的指令名称。")
            }
        default:
            break
        }
    }
}

package struct AppCommand: Identifiable, Codable, Equatable, Sendable {
    package var id: UUID
    package var featureID: FeatureID
    package var templateID: String?
    package var title: String
    package var action: ActionKind
    package var target: String
    package var applicationBookmark: Data?
    package var hotKey: HotKey?
    package var isEnabled: Bool

    package init(
        id: UUID = UUID(),
        featureID: FeatureID = .shortcuts,
        templateID: String? = nil,
        title: String = "",
        action: ActionKind,
        target: String = "",
        applicationBookmark: Data? = nil,
        hotKey: HotKey? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.featureID = featureID
        self.templateID = templateID
        self.title = title
        self.action = action
        self.target = target
        self.applicationBookmark = applicationBookmark
        self.hotKey = hotKey
        self.isEnabled = isEnabled
    }
}

package typealias PluginCommand = AppCommand
