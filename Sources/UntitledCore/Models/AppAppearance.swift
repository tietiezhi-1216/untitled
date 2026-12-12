import AppKit

package enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    package var appKitAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Workspace switching animation styles.
/// Legacy geometric slide/push values removed so all panel switches (including the top title toolbar)
/// use calm fade-out / fade-in transitions without vertical or horizontal rolling.
package enum PageTransitionStyle: String, CaseIterable, Identifiable {
    case fade
    case instantRail
    case none

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .fade: "淡入淡出"
        case .instantRail: "仅边栏滑动"
        case .none: "无动画"
        }
    }

    package var summary: String {
        switch self {
        case .fade: "切换面板与标签时整体柔和淡出淡入，包含标题工具栏"
        case .instantRail: "内容即时切换，仅左侧液态玻璃选中框滑动"
        case .none: "关闭全部切换过渡动画"
        }
    }
}
