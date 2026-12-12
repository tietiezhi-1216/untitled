import AppKit
import SwiftUI

package enum PanelLayout {
    package static let coordinateSpace = "panel.content"
    package static let sidebarWidth: CGFloat = 224
    package static let iconRailWidth: CGFloat = 64
    package static let floatingRailWidth: CGFloat = 76
    package static let floatingRailLeadingInset: CGFloat = 10
    package static let floatingRailTopInset: CGFloat = 10
    package static let floatingRailBottomInset: CGFloat = 10
    package static let floatingRailCornerRadius: CGFloat = 18
    package static let pageHeaderHeight: CGFloat = 52
    package static let contentInset: CGFloat = 28
    package static let contentVerticalInset: CGFloat = 16
    package static let rowInset: CGFloat = 18
    package static let itemSpacing: CGFloat = 16
    package static let iconSize: CGFloat = 40
    package static let actionWidth: CGFloat = 76
    package static let headerActionSize: CGFloat = 32
    package static let headerActionSpacing: CGFloat = 8
}

private struct ContentHasInsetsKey: EnvironmentKey { static let defaultValue = true }
private struct TrailingScrollGutterKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
private struct TopSafeAreaInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
private struct BodyTransitionStyleKey: EnvironmentKey { static let defaultValue: PageTransitionStyle = .fade }
private struct BodyTransitionForwardKey: EnvironmentKey { static let defaultValue = true }
private struct BodyTransitionTriggerKey: EnvironmentKey { static let defaultValue = 0 }

package extension EnvironmentValues {
    var pluginContentHasInsets: Bool {
        get { self[ContentHasInsetsKey.self] }
        set { self[ContentHasInsetsKey.self] = newValue }
    }
    var pluginTrailingScrollGutter: CGFloat {
        get { self[TrailingScrollGutterKey.self] }
        set { self[TrailingScrollGutterKey.self] = newValue }
    }
    var panelTopSafeAreaInset: CGFloat {
        get { self[TopSafeAreaInsetKey.self] }
        set { self[TopSafeAreaInsetKey.self] = newValue }
    }
    var panelBodyTransitionStyle: PageTransitionStyle {
        get { self[BodyTransitionStyleKey.self] }
        set { self[BodyTransitionStyleKey.self] = newValue }
    }
    var panelBodyTransitionForward: Bool {
        get { self[BodyTransitionForwardKey.self] }
        set { self[BodyTransitionForwardKey.self] = newValue }
    }
    var panelBodyTransitionTrigger: Int {
        get { self[BodyTransitionTriggerKey.self] }
        set { self[BodyTransitionTriggerKey.self] = newValue }
    }
}

/// Unified Liquid Glass scroll container used by galleries.
package struct PanelGalleryScroll<Content: View>: View {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let content: Content

    package init(leadingInset: CGFloat, trailingInset: CGFloat, @ViewBuilder content: () -> Content) {
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
        self.content = content()
    }

    package var body: some View {
        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        ScrollView {
            content
                .padding(.leading, leadingInset)
                .padding(.trailing, max(trailingInset - scrollerWidth, 12))
        }
        .scrollContentBackground(.hidden)
        .panelHideTopScrollEdgeEffect()
        .panelUnifiedOverlayScrollbar()
    }
}

/// Applies a unified, edge-aligned, non-collapsing Liquid Glass scrollbar (zero black track)
/// to every ScrollView, Form, and List inside the window.
package extension View {
    func panelUnifiedOverlayScrollbar() -> some View {
        background {
            PanelUnifiedScrollChrome()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct PanelUnifiedScrollChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) { anchor.scheduleApply() }

    final class Anchor: NSView {
        private var applyScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil else { return }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(reapply),
                name: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil
            )
            scheduleApply()
        }

        @objc nonisolated private func reapply() {
            DispatchQueue.main.async { [weak self] in self?.scheduleApply() }
        }

        func scheduleApply() {
            guard !applyScheduled else { return }
            applyScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.applyScheduled = false
                self.apply()
            }
        }

        func apply() {
            guard let root = window?.contentView else { return }
            Self.configureScrollViews(in: root)
        }

        static func configureScrollViews(in view: NSView) {
            if let scroll = view as? NSScrollView {
                if scroll.drawsBackground { scroll.drawsBackground = false }
                // Legacy non-collapsing scroller reserves a dedicated edge column so
                // scrollbars sit at the exact same right-edge position across all panels
                // and never overlap content, while PanelGlassScroller replaces the black
                // default track with a translucent Liquid Glass capsule.
                if scroll.scrollerStyle != .legacy { scroll.scrollerStyle = .legacy }
                if scroll.autohidesScrollers { scroll.autohidesScrollers = false }
                if let current = scroll.verticalScroller, !(current is PanelGlassScroller) {
                    let scroller = PanelGlassScroller(frame: current.frame)
                    scroller.controlSize = .regular
                    scroll.verticalScroller = scroller
                }
            }
            for subview in view.subviews {
                configureScrollViews(in: subview)
            }
        }
    }
}

final class PanelGlassScroller: NSScroller {
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        needsDisplay = true
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // Intentionally empty: suppresses AppKit's opaque black/gray legacy track.
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, knobProportion > 0, knobProportion < 1 else { return }
        let slot = rect(for: .knobSlot).insetBy(dx: 0, dy: 6)
        let knob = rect(for: .knob).insetBy(dx: 0, dy: 2)
        let width: CGFloat = min(8, slot.width, knob.width)
        guard width > 0 else { return }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let trackAlpha: CGFloat = increasedContrast ? 0.16 : 0.065
            let trackRimAlpha: CGFloat = increasedContrast ? 0.24 : 0.12
            let knobAlpha: CGFloat = increasedContrast ? 0.78 : (isHovered ? 0.56 : 0.36)
            let knobRimAlpha: CGFloat = increasedContrast ? 0.45 : (isHovered ? 0.34 : 0.22)

            drawGlassCapsule(in: slot, width: width, fillAlpha: trackAlpha, rimAlpha: trackRimAlpha)
            drawGlassCapsule(in: knob, width: width, fillAlpha: knobAlpha, rimAlpha: knobRimAlpha)
        }
    }

    private func drawGlassCapsule(in rect: NSRect, width: CGFloat, fillAlpha: CGFloat, rimAlpha: CGFloat) {
        guard rect.height > width else { return }
        let shape = NSRect(
            x: rect.midX - width / 2,
            y: rect.minY,
            width: width,
            height: rect.height
        )
        let radius = width / 2
        let path = NSBezierPath(roundedRect: shape, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(fillAlpha).setFill()
        path.fill()

        let strokeShape = shape.insetBy(dx: 0.25, dy: 0.25)
        let strokePath = NSBezierPath(roundedRect: strokeShape, xRadius: max(0, radius - 0.25), yRadius: max(0, radius - 0.25))
        strokePath.lineWidth = 0.5
        NSColor.white.withAlphaComponent(rimAlpha).setStroke()
        strokePath.stroke()
    }
}

struct PanelIcon: View {
    let symbol: String
    var size: CGFloat = PanelLayout.iconSize

    package var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.475, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: size / 4))
            .accessibilityHidden(true)
    }
}

/// SF Symbol icon inside a macOS 26 Liquid Glass squircle badge.
package struct PanelSymbolBadge: View {
    package var symbol: String
    package var tint: Color = .accentColor
    package var size: CGFloat = 48
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    package init(symbol: String, tint: Color = .accentColor, size: CGFloat = 48) {
        self.symbol = symbol
        self.tint = tint
        self.size = size
    }

    package var body: some View {
        let corner = size * 0.26
        let glyph = Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)

        Group {
            if !reduceTransparency {
                glyph
                    .background(
                        LinearGradient(
                            colors: [tint.opacity(0.22), tint.opacity(0.11)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: corner, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.24), tint.opacity(0.16), Color.clear],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.75
                            )
                    }
            } else {
                glyph
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Shared chrome for native Buttons and Menus in the plugin header.
struct PluginHeaderIconStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed, prominent: prominent)
    }

    private struct Face<Label: View>: View {
        let label: Label
        let pressed: Bool
        let prominent: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @ViewState private var hovered = false

        private var fill: Color {
            let tint: Color = prominent && enabled ? .accentColor : .primary
            if !enabled { return tint.opacity(0.045) }
            if pressed { return tint.opacity(0.24) }
            if hovered { return tint.opacity(0.16) }
            return tint.opacity(prominent ? 0.16 : 0.085)
        }

        var body: some View {
            let base = label
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(enabled ? 1 : 0.42))
                .frame(width: PanelLayout.headerActionSize, height: PanelLayout.headerActionSize)
                .contentShape(Circle())
                .onHover { hovered = $0 }
            #if compiler(>=6.2)
            if !reduceTransparency, #available(macOS 26, *) {
                let glass: Glass = prominent && enabled ? .regular.tint(.accentColor).interactive() : .regular.interactive()
                base.glassEffect(glass, in: .circle)
            } else {
                fallbackFace(base)
            }
            #else
            fallbackFace(base)
            #endif
        }

        private func fallbackFace(_ content: some View) -> some View {
            content
                .background(fill, in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.25 : 0.09))
                        .allowsHitTesting(false)
                }
        }
    }
}

/// A passive AppKit tracking rect also works over native menus and disabled
/// controls, where SwiftUI's .help isn't consistently displayed.
struct PluginHeaderHoverTracking: NSViewRepresentable {
    let title: String
    let show: (Bool) -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.title = title
        anchor.show = show
    }
    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) {
        anchor.show = nil
        anchor.dismiss()
    }

    final class Anchor: NSView {
        private static weak var active: Anchor?
        var title = ""
        var show: ((Bool) -> Void)?
        var waitForDwell: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        private var tracking: NSTrackingArea?
        private var delay: Task<Void, Never>?
        private var monitor: Any?
        private var isShowing = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            dismiss()
            if window != nil { updateTrackingAreas() }
        }

        override func layout() {
            super.layout()
            if window != nil && tracking == nil { updateTrackingAreas() }
        }

        override func viewDidHide() { super.viewDidHide(); dismiss() }

        override func mouseEntered(with event: NSEvent) {
            guard let window, !title.isEmpty, Self.active !== self else { return }
            Self.active?.dismiss()
            Self.active = self
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                name: NSWindow.didResignKeyNotification, object: window)
            // Observe only while hovered, and never consume the event.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel,
            ]) { [weak self] event in
                self?.dismiss()
                return event
            }

            delay = Task { @MainActor [weak self, wait = waitForDwell] in
                do { try await wait(.milliseconds(300)); try Task.checkCancellation() } catch { return }
                guard let self, Self.active === self else { return }
                delay = nil
                guard self.window?.isVisible == true, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else {
                    dismiss()
                    return
                }
                isShowing = true
                show?(true)
            }
        }

        override func mouseExited(with event: NSEvent) { dismiss() }

        @objc private func windowResignedKey(_: Notification) { dismiss() }

        func dismiss() {
            delay?.cancel()
            delay = nil
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            if Self.active === self { Self.active = nil }
            if isShowing {
                isShowing = false
                show?(false)
            }
        }
    }
}

private struct PluginHeaderHint: ViewModifier {
    let title: String
    @ViewState private var visible = false
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background { PluginHeaderHoverTracking(title: title, show: { visible = $0 }).accessibilityHidden(true) }
            .overlay {
                if visible {
                    PluginHeaderHintPlacement {
                        let shape = RoundedRectangle(cornerRadius: 7)
                        Text(verbatim: title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .foregroundStyle(.primary)
                            .background(Color(nsColor: .controlBackgroundColor), in: shape)
                            .overlay { shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.55 : 0.17)) }
                            .shadow(color: .black.opacity(0.24), radius: 5, y: 2)
                            .panelRegion("plugin.header.hoverHint")
                    }
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .zIndex(visible ? 1 : 0)
    }
}

/// Size to the underlying icon; place the label out of flow in the header's padding.
private struct PluginHeaderHintPlacement: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: PanelLayout.headerActionSize,
                                                            height: PanelLayout.headerActionSize))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let label = subviews.first else { return }
        let size = label.sizeThatFits(ProposedViewSize(width: 240, height: nil))
        let rightEdge = bounds.maxX + PanelLayout.contentInset - 8
        let x = min(bounds.midX - size.width / 2, rightEdge - size.width)
        label.place(at: CGPoint(x: x, y: bounds.maxY + 6), anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}

extension View {
    func pluginHeaderHint(_ title: String) -> some View {
        modifier(PluginHeaderHint(title: title))
    }

    @ViewBuilder
    package func panelGlassButton(prominent: Bool = false, circular: Bool = false, capsule: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let shape: ButtonBorderShape = circular ? .circle : (capsule ? .capsule : .roundedRectangle(radius: 10))
            if prominent {
                self.buttonStyle(.glassProminent)
                    .buttonBorderShape(shape)
                    .controlSize(.regular)
            } else {
                self.buttonStyle(.glass)
                    .buttonBorderShape(shape)
                    .controlSize(.regular)
            }
        } else {
            if prominent { self.buttonStyle(.borderedProminent) }
            else { self.buttonStyle(.bordered) }
        }
        #else
        if prominent { self.buttonStyle(.borderedProminent) }
        else { self.buttonStyle(.bordered) }
        #endif
    }

    @ViewBuilder
    package func panelHideTopScrollEdgeEffect() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            self.scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func panelHideWindowToolbarBackground() -> some View {
        if #available(macOS 15, *) {
            self.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            self.toolbarBackground(.hidden, for: .windowToolbar)
        }
    }

    @ViewBuilder
    package func panelTranslucentWindowBackground(reduceTransparency: Bool) -> some View {
        let style = reduceTransparency
            ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
            : AnyShapeStyle(.thinMaterial)
        if #available(macOS 15, *) {
            self.containerBackground(style, for: .window)
        } else {
            self.background(style)
        }
    }

    @ViewBuilder
    package func panelWindowDragArea() -> some View {
        if #available(macOS 15, *) {
            self.gesture(WindowDragGesture())
        } else {
            self
        }
    }

    package func panelRegion(_ identifier: String) -> some View {
        #if DEBUG
        self.background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: PanelLayoutBoundsKey.self,
                    value: [identifier: geometry.frame(in: .named(PanelLayout.coordinateSpace))]
                )
            }
            .allowsHitTesting(false)
        }
        .accessibilityIdentifier(identifier)
        #else
        self.accessibilityIdentifier(identifier)
        #endif
    }
}

extension ToolbarContent {
    @ToolbarContentBuilder
    func panelUnifiedToolbarGroup() -> some ToolbarContent {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            self.sharedBackgroundVisibility(.visible)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

package struct PanelSeamlessWindowChrome: NSViewRepresentable {
    package init() {}
    package func makeNSView(context: Context) -> ChromeView { ChromeView() }
    package func updateNSView(_ view: ChromeView, context: Context) { view.configure() }

    package final class ChromeView: NSView {
        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                for name in [
                    NSWindow.didResizeNotification,
                    NSWindow.didEndLiveResizeNotification,
                    NSWindow.didExitFullScreenNotification,
                    NSWindow.didBecomeKeyNotification
                ] {
                    NotificationCenter.default.addObserver(
                        self,
                        selector: #selector(repositionTrafficLights),
                        name: name,
                        object: window
                    )
                }
            }
            configure()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                self?.configure()
            }
        }

        @objc nonisolated private func repositionTrafficLights() {
            DispatchQueue.main.async { [weak self] in
                self?.layoutTrafficLights()
            }
        }

        func configure() {
            guard let window else { return }
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            // Attach a minimal empty unified toolbar so AppKit expands NSTitlebarView to 52pt
            // and centers the native traffic lights comfortably inside the floating glass rail.
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "UntitledUnifiedTitlebar")
                toolbar.showsBaselineSeparator = false
                window.toolbar = toolbar
            }
            if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if !window.isMovableByWindowBackground { window.isMovableByWindowBackground = true }
            if let toolbar = window.toolbar {
                toolbar.showsBaselineSeparator = false
                for index in toolbar.items.indices.reversed()
                where toolbar.items[index].itemIdentifier == .toggleSidebar {
                    toolbar.removeItem(at: index)
                }
            }
            if let splitController = findSplitViewController(in: window),
               let sidebarItem = splitController.splitViewItems.first(where: { $0.behavior == .sidebar })
                   ?? splitController.splitViewItems.first {
                if sidebarItem.canCollapse { sidebarItem.canCollapse = false }
                if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false }
            }
            layoutTrafficLights()
        }

        /// Horizontally centers the native traffic lights inside the floating Liquid Glass rail
        /// while keeping them inside NSTitlebarView's native vertical bounds for reliable hit-testing.
        private func layoutTrafficLights() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            let buttons: [NSButton] = [.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
            guard buttons.count == 3 else { return }

            let spacing: CGFloat = 8
            let buttonWidth = buttons[0].frame.width
            let totalWidth = buttonWidth * 3 + spacing * 2
            let railCenterX = PanelLayout.floatingRailLeadingInset + PanelLayout.floatingRailWidth / 2
            let startX = round(railCenterX - totalWidth / 2)

            for (index, button) in buttons.enumerated() {
                var frame = button.frame
                let targetX = startX + CGFloat(index) * (buttonWidth + spacing)
                if abs(frame.origin.x - targetX) > 0.5 {
                    frame.origin.x = targetX
                    button.setFrameOrigin(frame.origin)
                }
            }
        }

        private func findSplitViewController(in window: NSWindow) -> NSSplitViewController? {
            if let rootController = window.contentViewController,
               let split = findSplitViewController(in: rootController) {
                return split
            }
            if let contentView = window.contentView {
                return findSplitViewController(in: contentView)
            }
            return nil
        }

        private func findSplitViewController(in controller: NSViewController) -> NSSplitViewController? {
            if let split = controller as? NSSplitViewController { return split }
            for child in controller.children {
                if let found = findSplitViewController(in: child) { return found }
            }
            return nil
        }

        private func findSplitViewController(in view: NSView) -> NSSplitViewController? {
            if let splitView = view as? NSSplitView,
               let splitController = splitView.delegate as? NSSplitViewController {
                return splitController
            }
            for subview in view.subviews {
                if let found = findSplitViewController(in: subview) { return found }
            }
            return nil
        }
    }
}

#if DEBUG
// 布局回归检查读取实际渲染坐标；Release 不安装这些测量视图。
struct PanelLayoutBoundsKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}
#endif

struct PanelSettingsLink: View {
    var iconOnly = false

    var body: some View {
        SettingsLink {
            if iconOnly {
                Image(systemName: "gearshape")
            } else {
                Label("设置", systemImage: "gearshape")
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel("应用设置")
        .help("应用设置（⌘,）")
        .fixedSize()
        .panelRegion("panel.settings")
    }
}

struct PanelSearchField: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Binding var text: String
    var compact = true
    var inSidebar = false

    package var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("搜索插件", text: $text)
                .textFieldStyle(.plain)
                .accessibilityLabel("搜索插件")
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .font(.system(size: compact ? 12 : 13))
        .frame(height: compact ? 30 : 36)
        .modifier(PanelSearchSurface(reduceTransparency: reduceTransparency, compact: compact, inSidebar: inSidebar))
    }
}

struct PanelSidebarCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed)
    }

    private struct Face<Label: View>: View {
        let label: Label
        let pressed: Bool
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @ViewState private var hovered = false

        var body: some View {
            label
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background {
                    if reduceTransparency {
                        Capsule().fill(Color(nsColor: .controlBackgroundColor))
                    } else {
                        Capsule().fill(Color.primary.opacity(pressed ? 0.16 : (hovered ? 0.13 : 0.08)))
                    }
                }
                .overlay {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(reduceTransparency ? 0.2 : 0.10), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .contentShape(Capsule())
                .onHover { hovered = $0 }
        }
    }
}

struct PanelGlassContainer<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct PanelSearchSurface: ViewModifier {
    let reduceTransparency: Bool
    let compact: Bool
    var inSidebar = false

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: compact ? 15 : 10))
        } else if inSidebar {
            content
                .background(Color.primary.opacity(0.08), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                content.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                content.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: compact ? 15 : 10))
            }
            #else
            content.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: compact ? 15 : 10))
            #endif
        }
    }
}

/// Liquid Glass full-capsule button style for header actions (e.g., 区域截图 / 录屏).
package struct PanelGlassCapsuleButtonStyle: ButtonStyle {
    package var prominent: Bool

    package init(prominent: Bool = false) {
        self.prominent = prominent
    }

    package func makeBody(configuration: Configuration) -> some View {
        Face(label: configuration.label, pressed: configuration.isPressed, prominent: prominent)
    }

    private struct Face<Label: View>: View {
        let label: Label
        let pressed: Bool
        let prominent: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @ViewState private var hovered = false

        var body: some View {
            let base = label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(prominent ? Color.white.opacity(enabled ? 1 : 0.55) : Color.primary.opacity(enabled ? 0.96 : 0.42))
                .padding(.horizontal, 14)
                .frame(height: 32)
                .contentShape(Capsule())
                .onHover { hovered = $0 }

            #if compiler(>=6.2)
            if #available(macOS 26.0, *), !reduceTransparency {
                if prominent {
                    base
                        .background(
                            Capsule()
                                .fill(Color.accentColor.opacity(pressed ? 0.92 : (hovered ? 0.84 : 0.74)))
                        )
                        .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.36), Color.white.opacity(0.10)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 0.7
                                )
                                .allowsHitTesting(false)
                        }
                } else {
                    base
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(pressed ? 0.16 : (hovered ? 0.11 : 0.06)))
                        )
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.24), Color.primary.opacity(0.08)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 0.7
                                )
                                .allowsHitTesting(false)
                        }
                }
            } else {
                fallbackCapsule(base)
            }
            #else
            fallbackCapsule(base)
            #endif
        }

        private func fallbackCapsule(_ base: some View) -> some View {
            base
                .background {
                    if prominent {
                        Capsule().fill(Color.accentColor.opacity(pressed ? 0.95 : (hovered ? 0.88 : 0.80)))
                    } else if reduceTransparency {
                        Capsule().fill(Color(nsColor: .controlBackgroundColor))
                    } else {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(prominent ? 0.25 : 0.18), lineWidth: 0.7)
                        .allowsHitTesting(false)
                }
        }
    }
}

package extension View {
    func panelGlassCapsuleButton(prominent: Bool = false) -> some View {
        buttonStyle(PanelGlassCapsuleButtonStyle(prominent: prominent))
    }
}
