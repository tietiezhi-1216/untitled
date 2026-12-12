import SwiftUI

/// Unified page layout that anchors the top header band at the traffic-light centerline
/// and places the clipped scrollable body strictly below the window's top safe area.
/// This prevents AppKit/SwiftUI `ScrollView` and `Form` containers from expanding upward
/// behind the translucent header or intercepting clicks on header tabs and action buttons.
package struct FeaturePageScaffold<Header: View, Content: View>: View {
    @Environment(\.panelTopSafeAreaInset) private var topSafeAreaInset
    @Environment(\.panelBodyTransitionStyle) private var transitionStyle
    @Environment(\.panelBodyTransitionForward) private var transitionForward
    @Environment(\.panelBodyTransitionTrigger) private var transitionTrigger
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var bodySettled = false
    private let spacing: CGFloat
    private let header: Header
    private let content: Content

    package init(
        spacing: CGFloat = 10,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content
    ) {
        self.spacing = spacing
        self.header = header()
        self.content = content()
    }

    private var headerBandHeight: CGFloat {
        max(PanelLayout.pageHeaderHeight + spacing, topSafeAreaInset + 2)
    }

    private var usesGeometricEntry: Bool {
        guard !reduceMotion, transitionTrigger > 0 else { return false }
        switch transitionStyle {
        case .verticalSlide, .horizontalPush, .springLift:
            return true
        case .fade, .instantRail, .none:
            return false
        }
    }

    private var entryOffset: CGSize {
        guard usesGeometricEntry, !bodySettled else { return .zero }
        switch transitionStyle {
        case .verticalSlide:
            return CGSize(width: 0, height: transitionForward ? 18 : -18)
        case .horizontalPush:
            return CGSize(width: transitionForward ? 24 : -24, height: 0)
        case .springLift:
            return CGSize(width: 0, height: 12)
        case .fade, .instantRail, .none:
            return .zero
        }
    }

    private var entryScale: CGFloat {
        guard usesGeometricEntry, !bodySettled, transitionStyle == .springLift else { return 1 }
        return 0.985
    }

    private var entryAnimation: Animation {
        switch transitionStyle {
        case .springLift:
            .spring(response: 0.24, dampingFraction: 0.88)
        default:
            .spring(response: 0.22, dampingFraction: 0.90)
        }
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: headerBandHeight, alignment: .top)
                .zIndex(1)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .scaleEffect(entryScale, anchor: .center)
                .offset(entryOffset)
                .clipped()
                .panelHideTopScrollEdgeEffect()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if usesGeometricEntry {
                bodySettled = false
                withAnimation(entryAnimation) {
                    bodySettled = true
                }
            } else {
                bodySettled = true
            }
        }
    }
}

/// Switches inner feature tabs with a clean sequential fade-out / fade-in transition
/// while leaving `FeaturePageHeader` completely stationary.
package struct FeatureTabContent<Page: Hashable, Content: View>: View {
    private let page: Page
    private let content: (Page) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelBodyTransitionStyle) private var transitionStyle
    @ViewState private var displayedPage: Page
    @ViewState private var opacity: Double = 1
    @ViewState private var fadeTask: Task<Void, Never>?

    package init(page: Page, @ViewBuilder content: @escaping (Page) -> Content) {
        self.page = page
        self.content = content
        self._displayedPage = ViewState(wrappedValue: page)
    }

    private var shouldFade: Bool {
        !reduceMotion && transitionStyle != .none && transitionStyle != .instantRail
    }

    package var body: some View {
        content(displayedPage)
            .id(displayedPage)
            .opacity(opacity)
            .panelUnifiedOverlayScrollbar()
            .onChange(of: page) { _, target in
                fadeTask?.cancel()
                fadeTask = nil
                if target == displayedPage {
                    if opacity < 1 {
                        withAnimation(.easeOut(duration: 0.12)) {
                            opacity = 1
                        }
                    }
                    return
                }
                guard shouldFade else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        displayedPage = target
                        opacity = 1
                    }
                    return
                }
                fadeTask = Task { @MainActor in
                    withAnimation(.easeIn(duration: 0.07)) {
                        opacity = 0
                    }
                    try? await Task.sleep(for: .milliseconds(70))
                    guard !Task.isCancelled else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        displayedPage = target
                    }
                    withAnimation(.easeOut(duration: 0.13)) {
                        opacity = 1
                    }
                    fadeTask = nil
                }
            }
            .onDisappear {
                fadeTask?.cancel()
                fadeTask = nil
                opacity = 1
                displayedPage = page
            }
    }
}

/// Unified borderless single-row workspace header (Option D + F):
/// - Left: bold feature title + subtle `?` info button (popover + tooltip for feature description).
/// - Right: custom Liquid Glass pill segmented tabs and/or Liquid Glass capsule action buttons.
/// - Zero horizontal or vertical divider lines; feature toggles live in Settings → 功能模块.
package struct FeaturePageHeader<Trailing: View>: View {
    private let title: String
    private let summary: String
    private let trailing: Trailing

    package init(
        title: String,
        summary: String,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.summary = summary
        self.trailing = trailing()
    }

    package var body: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                if !summary.isEmpty {
                    FeatureInfoButton(title: title, summary: summary)
                }
            }

            Spacer(minLength: 12)

            trailing
        }
        .frame(height: PanelLayout.pageHeaderHeight)
        .padding(.horizontal, PanelLayout.contentInset)
    }
}

package extension FeaturePageHeader where Trailing == EmptyView {
    init(title: String, summary: String) {
        self.init(title: title, summary: summary) { EmptyView() }
    }
}

package extension FeaturePageHeader {
    /// Unified single-row header with Liquid Glass pill tabs and optional trailing Liquid Glass action buttons.
    init<Page: Hashable & CaseIterable & RawRepresentable, Actions: View>(
        title: String,
        summary: String,
        selection: Binding<Page>,
        hasActions: Bool = true,
        @ViewBuilder actions: () -> Actions
    ) where Page.RawValue == String, Page.AllCases: RandomAccessCollection, Trailing == FeatureHeaderControls<Page, Actions> {
        self.init(title: title, summary: summary) {
            FeatureHeaderControls(
                label: title,
                selection: selection,
                hasActions: hasActions,
                actions: actions
            )
        }
    }

    /// Unified single-row header with Liquid Glass pill tabs and no extra action buttons.
    init<Page: Hashable & CaseIterable & RawRepresentable>(
        title: String,
        summary: String,
        selection: Binding<Page>
    ) where Page.RawValue == String, Page.AllCases: RandomAccessCollection, Trailing == FeatureHeaderControls<Page, EmptyView> {
        self.init(title: title, summary: summary, selection: selection, hasActions: false) {
            EmptyView()
        }
    }
}

package struct FeatureHeaderControls<Page: Hashable & CaseIterable & RawRepresentable, Actions: View>: View
where Page.RawValue == String, Page.AllCases: RandomAccessCollection {
    @Binding private var selection: Page
    private let label: String
    private let hasActions: Bool
    private let actions: Actions

    package init(
        label: String,
        selection: Binding<Page>,
        hasActions: Bool,
        @ViewBuilder actions: () -> Actions
    ) {
        self.label = label
        self._selection = selection
        self.hasActions = hasActions
        self.actions = actions()
    }

    package var body: some View {
        HStack(alignment: .center, spacing: 12) {
            LiquidGlassSegmentedTabs(label: label, selection: $selection)

            if hasActions {
                HStack(alignment: .center, spacing: 8) {
                    actions
                }
            }
        }
    }
}

/// Custom macOS 26 Liquid Glass capsule segmented tabs:
/// translucent glass capsule track + sliding frosted glass active pill, zero vertical separators.
package struct LiquidGlassSegmentedTabs<Page: Hashable & CaseIterable & RawRepresentable>: View
where Page.RawValue == String, Page.AllCases: RandomAccessCollection {
    let label: String
    @Binding var selection: Page
    @Namespace private var tabNamespace
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    package init(label: String, selection: Binding<Page>) {
        self.label = label
        self._selection = selection
    }

    package var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(Page.allCases), id: \.self) { page in
                LiquidGlassTabButton(
                    title: page.rawValue,
                    isSelected: selection == page,
                    namespace: tabNamespace
                ) {
                    if reduceMotion {
                        selection = page
                    } else {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                            selection = page
                        }
                    }
                }
            }
        }
        .padding(3)
        .background {
            trackSurface
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var trackSurface: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !reduceTransparency {
            Capsule()
                .fill(Color.primary.opacity(0.055))
                .glassEffect(.regular, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.primary.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.65
                        )
                        .allowsHitTesting(false)
                }
        } else {
            fallbackTrack
        }
        #else
        fallbackTrack
        #endif
    }

    private var fallbackTrack: some View {
        Capsule()
            .fill(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.ultraThinMaterial))
            .overlay {
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.65)
                    .allowsHitTesting(false)
            }
    }
}

private struct LiquidGlassTabButton: View {
    let title: String
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(Color.primary.opacity(isSelected ? 1.0 : (hovered ? 0.92 : 0.72)))
                .lineLimit(1)
                .padding(.horizontal, 13)
                .frame(height: 26)
                .background {
                    if isSelected {
                        activePill
                            .matchedGeometryEffect(id: "liquid.glass.tab.active", in: namespace)
                    } else if hovered {
                        Capsule().fill(Color.primary.opacity(0.07))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private var activePill: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !reduceTransparency {
            Capsule()
                .fill(Color.white.opacity(0.18))
                .glassEffect(.regular, in: .capsule)
                .overlay {
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.36), Color.white.opacity(0.10)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.65
                        )
                        .allowsHitTesting(false)
                }
        } else {
            Capsule()
                .fill(Color.primary.opacity(0.16))
                .overlay {
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.65)
                        .allowsHitTesting(false)
                }
        }
        #else
        Capsule()
            .fill(Color.primary.opacity(0.16))
            .overlay {
                Capsule()
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.65)
                    .allowsHitTesting(false)
            }
        #endif
    }
}

private struct FeatureInfoButton: View {
    let title: String
    let summary: String
    @ViewState private var showingPopover = false
    @ViewState private var hovered = false

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            Image(systemName: "questionmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.primary.opacity(hovered || showingPopover ? 0.94 : 0.62))
                .frame(width: 21, height: 21)
                .background(
                    Color.primary.opacity(hovered || showingPopover ? 0.16 : 0.09),
                    in: Circle()
                )
                .overlay {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
                        .allowsHitTesting(false)
                }
        }
        .buttonStyle(.plain)
        .help(summary)
        .accessibilityLabel("\(title)说明")
        .onHover { hovered = $0 }
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: 280, alignment: .leading)
        }
    }
}
