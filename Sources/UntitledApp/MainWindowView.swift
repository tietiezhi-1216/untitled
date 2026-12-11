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
            withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                selection = destination
            }
        case .verticalSlide, .horizontalPush, .springLift:
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                selection = destination
            }
        }
    }

    private var contentTransition: AnyTransition {
        switch effectiveTransition {
        case .verticalSlide:
            .asymmetric(
                insertion: .move(edge: transitionForward ? .bottom : .top),
                removal: .move(edge: transitionForward ? .top : .bottom)
            )
        case .horizontalPush:
            .asymmetric(
                insertion: .move(edge: transitionForward ? .trailing : .leading),
                removal: .move(edge: transitionForward ? .leading : .trailing)
            )
        case .springLift:
            .asymmetric(
                insertion: .scale(scale: 0.982, anchor: .center).combined(with: .offset(y: 12)),
                removal: .identity
            )
        case .instantRail, .none:
            .identity
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            iconRail
            Divider().opacity(0.45)
            detailWorkspace
        }
        .frame(minWidth: 780, minHeight: 560)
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
                selection = .feature(feature)
                store.requestedFeature = nil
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

    // MARK: - Narrow Icon-Only Rail (Option C)

    private var iconRail: some View {
        VStack(spacing: 8) {
            ForEach(FeatureID.allCases) { feature in
                IconRailItem(
                    symbol: feature.symbol,
                    title: feature.title,
                    isSelected: selection == .feature(feature),
                    isActive: store.isEnabled(feature),
                    namespace: railNamespace
                ) {
                    select(.feature(feature))
                }
            }

            Spacer(minLength: 12)

            Divider()
                .padding(.horizontal, 14)
                .opacity(0.5)

            IconRailItem(
                symbol: "hand.raised",
                title: "系统权限",
                isSelected: selection == .permissions,
                isActive: false,
                hasAttention: store.permissions.pendingRequest != nil,
                namespace: railNamespace
            ) {
                select(.permissions)
            }

            IconRailItem(
                symbol: "gearshape",
                title: "设置",
                isSelected: selection == .settings,
                isActive: false,
                namespace: railNamespace
            ) {
                select(.settings)
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 16)
        .frame(width: PanelLayout.iconRailWidth)
        .frame(maxHeight: .infinity)
        .background(.primary.opacity(0.02))
    }

    // MARK: - Single-Column Focused Workspace

    @ViewBuilder
    private var detailWorkspace: some View {
        VStack(alignment: .leading, spacing: 0) {
            workspaceHeader
            Divider().opacity(0.35)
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
        .animation(
            effectiveTransition == .none || effectiveTransition == .instantRail
                ? nil
                : .spring(response: 0.30, dampingFraction: 0.86),
            value: selection
        )
    }

    private var workspaceHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            switch selection {
            case .feature(let feature):
                VStack(alignment: .leading, spacing: 3) {
                    Text(feature.title)
                        .font(.title2.weight(.semibold))
                    Text(feature.subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Toggle(
                    isOn: Binding(
                        get: { store.isEnabled(feature) },
                        set: { store.setEnabled(feature, $0) }
                    )
                ) {
                    Text(store.isEnabled(feature) ? "已启用" : "已停用")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .labelsHidden()
                .help(store.isEnabled(feature) ? "停用\(feature.title)" : "启用\(feature.title)")

            case .permissions:
                VStack(alignment: .leading, spacing: 3) {
                    Text("系统权限")
                        .font(.title2.weight(.semibold))
                    Text("集中管理 macOS 系统授权，所有模块按需检查与触发")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.permissions.refreshForDisplay() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .panelGlassButton(circular: true)
                .help("刷新权限状态")

            case .settings:
                VStack(alignment: .leading, spacing: 3) {
                    Text("设置")
                        .font(.title2.weight(.semibold))
                    Text("外观、全局快捷键策略与软件更新")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.horizontal, PanelLayout.contentInset)
        .padding(.vertical, 18)
    }

    @ViewBuilder
    private var workspaceContent: some View {
        switch selection {
        case .feature(.screenshot):
            CaptureFeatureView(feature: modules.capture)
                .padding(.top, 16)
        case .feature(.speech):
            SpeechFeatureView(feature: modules.speech)
                .padding(.top, 16)
        case .feature(.peripheralSharing):
            ScrollView {
                PeripheralSharingFeatureView(feature: modules.sharing)
                    .padding(.horizontal, PanelLayout.contentInset)
                    .padding(.vertical, 16)
            }
            .scrollContentBackground(.hidden)
        case .feature(.wirelessMic):
            WirelessMicrophoneFeatureView(feature: modules.wirelessMic)
                .padding(.top, 16)
        case .feature(.proxy):
            ScrollView {
                SingBoxFeatureView(feature: modules.proxy)
                    .padding(.horizontal, PanelLayout.contentInset)
                    .padding(.vertical, 16)
            }
            .scrollContentBackground(.hidden)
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
    let isActive: Bool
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
                } else if isActive && !isSelected {
                    Circle()
                        .fill(Color.green.opacity(0.85))
                        .frame(width: 5, height: 5)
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
