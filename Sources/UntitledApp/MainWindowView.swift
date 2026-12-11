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
    @AppStorage("pageTransitionStyle") private var transitionStyle: PageTransitionStyle = .verticalSlide
    @Namespace private var railNamespace
    @Binding var selection: WorkspaceDestination
    @ViewState private var transitionForward = true
    let modules: AppModules

    private var effectiveTransition: PageTransitionStyle {
        reduceMotion ? .none : transitionStyle
    }

    private func select(_ destination: WorkspaceDestination) {
        guard selection != destination else { return }
        transitionForward = destination.railOrder >= selection.railOrder
        switch effectiveTransition {
        case .none:
            selection = destination
        case .instantRail:
            withAnimation(.spring(response: 0.22, dampingFraction: 0.88)) {
                selection = destination
            }
        case .verticalSlide, .horizontalPush:
            withAnimation(.spring(response: 0.22, dampingFraction: 0.90)) {
                selection = destination
            }
        case .springLift:
            withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                selection = destination
            }
        }
    }

    private var contentTransition: AnyTransition {
        switch effectiveTransition {
        case .verticalSlide:
            .asymmetric(
                insertion: .offset(y: transitionForward ? 20 : -20),
                removal: .identity
            )
        case .horizontalPush:
            .asymmetric(
                insertion: .offset(x: transitionForward ? 26 : -26),
                removal: .identity
            )
        case .springLift:
            .asymmetric(
                insertion: .scale(scale: 0.985, anchor: .center).combined(with: .offset(y: 12)),
                removal: .identity
            )
        case .instantRail, .none:
            .identity
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            floatingIconRail
            detailWorkspace
        }
        .ignoresSafeArea(.all, edges: .top)
        .frame(minWidth: 820, minHeight: 580)
        .panelTranslucentWindowBackground(reduceTransparency: reduceTransparency)
        .background {
            PanelSeamlessWindowChrome().allowsHitTesting(false)
        }
        .coordinateSpace(name: PanelLayout.coordinateSpace)
        .onAppear { [weak store] in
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
                store.requestedFeature = nil
            }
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
                .frame(height: 28)

            Capsule()
                .fill(Color.primary.opacity(0.16))
                .frame(width: 24, height: 1)
                .padding(.bottom, 4)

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

            Spacer(minLength: 12)

            Capsule()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 24, height: 1)
                .padding(.vertical, 2)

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
                .id(selection)
                .transition(contentTransition)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .panelUnifiedOverlayScrollbar()
    }

    @ViewBuilder
    private var workspaceContent: some View {
        switch selection {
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
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(Color.primary.opacity(isSelected ? 1 : (hovered ? 0.92 : 0.66)))
                    .frame(width: 40, height: 40)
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
