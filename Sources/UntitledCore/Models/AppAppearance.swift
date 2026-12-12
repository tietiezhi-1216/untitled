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
package enum PageTransitionStyle: String, CaseIterable, Identifiable {
    case fade
    case verticalSlide
    case horizontalPush
    case springLift
    case instantRail
    case none

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .fade: "淡入淡出"
        case .verticalSlide: "纵滑推入"
        case .horizontalPush: "横向推入"
        case .springLift: "轻弹浮现"
        case .instantRail: "仅边栏滑动"
        case .none: "无动画"
        }
    }

    package var summary: String {
        switch self {
        case .fade: "标题栏保持稳定，页面柔和淡出淡入"
        case .verticalSlide: "标题栏保持稳定，内容顺应侧栏方向上下推入"
        case .horizontalPush: "标题栏保持稳定，内容左右平滑推入"
        case .springLift: "标题栏保持稳定，内容轻幅缩放并弹性就位"
        case .instantRail: "内容即时切换，仅左侧液态玻璃选中框滑动"
        case .none: "关闭全部切换过渡动画"
        }
    }
}
