import AppKit
import SwiftUI
import UntitledCore
import UntitledFeatureCapture
import UntitledFeatureProxy
import UntitledFeatureSharing
import UntitledFeatureSpeech

enum WorkspaceDestination: Hashable {
    case feature(FeatureID)
    case permissions
    case settings

    var railOrder: Int {
        switch self {
        case .feature(let feature):
            FeatureID.allCases.firstIndex(of: feature) ?? 0
        case .permissions:
            FeatureID.allCases.count
        case .settings:
            FeatureID.allCases.count + 1
        }
    }
}

/// Option C: Calm, focused main window with narrow vertical icon-only rail.
struct MainWindowView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("pageTransitionStyle") private var transitionStyle: PageTransitionStyle = .fade
    @Namespace private var railNamespace
    @Binding var selection: WorkspaceDestination
    @ViewState private var displayedSelection: WorkspaceDestination
    @ViewState private var contentOpacity: Double = 1
    @ViewState private var transitionForward = true
    @ViewState private var transitionTrigger = 0
    @ViewState private var fadeTask: Task<Void, Never>?
    let modules: AppModules

    init(selection: Binding<WorkspaceDestination>, modules: AppModules) {
        self._selection = selection
        self._displayedSelection = ViewState(wrappedValue: selection.wrappedValue)
        self.modules = modules
    }

    private var effectiveTransition: PageTransitionStyle {
        reduceMotion ? .none : transitionStyle
    }

    private func select(_ destination: WorkspaceDestination) {
        guard selection != destination else { return }
        if effectiveTransition == .none {
            selection = destination
        } else {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.88)) {
                selection = destination
            }
        }
    }

    private func transitionDisplayedSelection(to destination: WorkspaceDestination) {
        fadeTask?.cancel()
        fadeTask = nil
        if destination == displayedSelection {
            if contentOpacity < 1 {
                withAnimation(.easeOut(duration: 0.12)) {
                    contentOpacity = 1
                }
            }
            return
        }

        transitionForward = destination.railOrder >= displayedSelection.railOrder
        switch effectiveTransition {
        case .fade:
            fadeTask = Task { @MainActor in
                withAnimation(.easeIn(duration: 0.075)) {
                    contentOpacity = 0
                }
                try? await Task.sleep(for: .milliseconds(75))
                guard !Task.isCancelled else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    displayedSelection = destination
                }
                withAnimation(.easeOut(duration: 0.14)) {
                    contentOpacity = 1
                }
                fadeTask = nil
            }
        case .verticalSlide, .horizontalPush, .springLift:
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                contentOpacity = 1
                transitionTrigger += 1
                displayedSelection = destination
            }
        case .instantRail, .none:
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                contentOpacity = 1
                displayedSelection = destination
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                floatingIconRail
                detailWorkspace
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea(.all, edges: .top)
            .environment(\.panelTopSafeAreaInset, proxy.safeAreaInsets.top)
        }
        .frame(minWidth: 820, minHeight: 580)
        .panelTranslucentWindowBackground(reduceTransparency: reduceTransparency)
        .background {
            PanelSeamlessWindowChrome().allowsHitTesting(false)
        }
        .coordinateSpace(name: PanelLayout.coordinateSpace)
        .onAppear { [weak store] in
            if displayedSelection != selection {
                displayedSelection = selection
                contentOpacity = 1
            }
            guard let store else { return }
            store.showMainWindow = {
                openWindow(id: "main")
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            store.permissions.presentManagement = {
                selection = .permissions
                openWindow(id: "main")
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            if let requested = store.requestedFeature {
                selection = .feature(requested)
                displayedSelection = .feature(requested)
                store.requestedFeature = nil
            }
        }
        .onDisappear {
            fadeTask?.cancel()
            fadeTask = nil
            contentOpacity = 1
            displayedSelection = selection
        }
        .onChange(of: selection) { _, destination in
            transitionDisplayedSelection(to: destination)
        }
        .onChange(of: store.requestedFeature) { _, feature in
            if let feature {
                if !store.isEnabled(feature) { store.setEnabled(feature, true) }
                select(.feature(feature))
                store.requestedFeature = nil
            }
        }
        .onChange(of: store.enabledFeatures) { _, _ in
            if case .feature(let current) = selection, !store.isEnabled(current) {
                if let fallback = FeatureID.allCases.first(where: { store.isEnabled($0) }) {
                    select(.feature(fallback))
                } else {
                    select(.settings)
                }
            }
        }
        .alert(
            "操作未完成",
            isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })
        ) {
            Button("好") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    // MARK: - Floating Liquid Glass Rail with Integrated Traffic Lights (Option D + F)

    private var floatingIconRail: some View {
        let enabledFeatures = FeatureID.allCases.filter { store.isEnabled($0) }
        let railShape = RoundedRectangle(cornerRadius: PanelLayout.floatingRailCornerRadius, style: .continuous)

        return VStack(spacing: 8) {
            // Reserves centered top space for the native macOS traffic lights inside the floating rail.
            Color.clear
                .frame(height: 24)

            Text(HostInfo.name)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary.opacity(0.56))
                .tracking(0.3)
                .lineLimit(1)
                .padding(.bottom, 8)

            ForEach(enabledFeatures) { feature in
                IconRailItem(
                    symbol: feature.symbol,
                    title: feature.title,
                    isSelected: selection == .feature(feature),
                    namespace: railNamespace
                ) {
                    select(.feature(feature))
                }
            }

            Spacer(minLength: 16)

            IconRailItem(
                symbol: "hand.raised",
                title: "系统权限",
                isSelected: selection == .permissions,
                hasAttention: store.permissions.pendingRequest != nil,
                namespace: railNamespace
            ) {
                select(.permissions)
            }

            IconRailItem(
                symbol: "gearshape",
                title: "设置",
                isSelected: selection == .settings,
                namespace: railNamespace
            ) {
                select(.settings)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 14)
        .frame(width: PanelLayout.floatingRailWidth)
        .frame(maxHeight: .infinity)
        .background {
            floatingRailSurface(shape: railShape)
        }
        .padding(.top, PanelLayout.floatingRailTopInset)
        .padding(.leading, PanelLayout.floatingRailLeadingInset)
        .padding(.bottom, PanelLayout.floatingRailBottomInset)
    }

    @ViewBuilder
    private func floatingRailSurface(shape: RoundedRectangle) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), !reduceTransparency {
            shape
                .fill(Color.primary.opacity(0.035))
                .glassEffect(.regular, in: shape)
                .overlay {
                    shape
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.24), Color.primary.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                        .allowsHitTesting(false)
                }
        } else {
            fallbackFloatingRailSurface(shape: shape)
        }
        #else
        fallbackFloatingRailSurface(shape: shape)
        #endif
    }

    private func fallbackFloatingRailSurface(shape: RoundedRectangle) -> some View {
        shape
            .fill(reduceTransparency ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor)) : AnyShapeStyle(.ultraThinMaterial))
            .overlay {
                shape
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }

    // MARK: - Borderless Unified Workspace Canvas (Option F)

    @ViewBuilder
    private var detailWorkspace: some View {
        ZStack(alignment: .topLeading) {
            workspaceContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .id(displayedSelection)
        }
        .opacity(contentOpacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .panelUnifiedOverlayScrollbar()
        .environment(\.panelBodyTransitionStyle, effectiveTransition)
        .environment(\.panelBodyTransitionForward, transitionForward)
        .environment(\.panelBodyTransitionTrigger, transitionTrigger)
    }

    @ViewBuilder
    private var workspaceContent: some View {
        switch displayedSelection {
        case .feature(.screenshot):
            CaptureFeatureView(feature: modules.capture)
        case .feature(.speech):
            SpeechFeatureView(feature: modules.speech)
        case .feature(.peripheralSharing):
            PeripheralSharingFeatureView(feature: modules.sharing)
        case .feature(.wirelessMic):
            WirelessMicrophoneFeatureView(feature: modules.wirelessMic)
        case .feature(.proxy):
            SingBoxFeatureView(feature: modules.proxy)
        case .feature(.shortcuts):
            ShortcutsWorkspaceView()
        case .permissions:
            PermissionsWorkspaceView(permissions: store.permissions)
        case .settings:
            SettingsWorkspaceView(permissions: store.permissions)
        }
    }
}

private struct IconRailItem: View {
    let symbol: String
    let title: String
    let isSelected: Bool
    var hasAttention: Bool = false
    let namespace: Namespace.ID
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: 16.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color.primary.opacity(isSelected ? 1 : (hovered ? 0.92 : 0.68)))
                    .frame(width: 42, height: 42)
                    .background {
                        selectionBackdrop(shape: shape)
                    }

                if hasAttention {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                        .offset(x: -5, y: 5)
                }
            }
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .onHover { hovered = $0 }
    }

    @ViewBuilder
    private func selectionBackdrop(shape: RoundedRectangle) -> some View {
        if isSelected {
            Group {
                if #available(macOS 26.0, *), !reduceTransparency {
                    shape
                        .fill(Color.primary.opacity(0.10))
                        .glassEffect(.regular.interactive(), in: shape)
                } else {
                    shape
                        .fill(Color.primary.opacity(0.14))
                        .overlay {
                            shape.strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.28), Color.primary.opacity(0.08)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.75
                            )
                        }
                }
            }
            .matchedGeometryEffect(id: "rail.selection", in: namespace)
        } else if hovered {
            shape.fill(Color.primary.opacity(0.07))
        }
    }
}
