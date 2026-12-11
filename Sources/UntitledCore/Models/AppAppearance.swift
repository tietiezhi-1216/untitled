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

/// Workspace switching animation styles. Every style keeps AppKit control opacity at 1.0
/// so macOS Liquid Glass vibrancy never flattens controls to black mid-transition.
package enum PageTransitionStyle: String, CaseIterable, Identifiable {
    case verticalSlide
    case horizontalPush
    case springLift
    case instantRail
    case none

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .verticalSlide: "纵滑推入"
        case .horizontalPush: "横向推入"
        case .springLift: "轻弹浮现"
        case .instantRail: "仅边栏滑动"
        case .none: "无动画"
        }
    }

    package var summary: String {
        switch self {
        case .verticalSlide: "顺应左侧图标轨方向上下平滑推入"
        case .horizontalPush: "左右方向平滑推入切换页面"
        case .springLift: "页面轻幅缩放并向上弹性就位"
        case .instantRail: "内容即时切换，仅左侧液态玻璃选中框滑动"
        case .none: "关闭全部切换过渡动画"
        }
    }
}
