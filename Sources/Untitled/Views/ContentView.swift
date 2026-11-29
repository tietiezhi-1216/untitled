import AppKit
import UntitledPluginSDK
import SwiftUI

package struct ContentView: View {
    @EnvironmentObject private var store: PluginStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewState private var selection: String
    @StateObject private var marketplace = PluginMarketplaceNavigation()

    package init(initialSelection: String = "__store__") {
        _selection = ViewState(wrappedValue: initialSelection)
    }

    private var selectedPlugin: InstalledPlugin? {
        store.installed.first { $0.id == selection }
    }

    package var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: PanelLayout.sidebarWidth)
            Group {
                if let plugin = selectedPlugin {
                    PluginWorkspaceView(pluginID: plugin.id).id(plugin.id)
                } else {
                    PluginStoreView(navigation: marketplace) { selection = $0 }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 880, minHeight: 580)
        .background { windowBackdrop }
        .background {
            PanelWindowAppearance(reduceTransparency: reduceTransparency)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .panelRegion("panel.root")
        .coordinateSpace(name: PanelLayout.coordinateSpace)
        .ignoresSafeArea(.container, edges: .top)
        .controlSize(.regular)
        .onAppear {
            let action = openWindow
            store.showMainWindow = {
                action(id: "main")
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            let settings = openSettings
            store.permissions.presentManagement = {
                NSApplication.shared.activate(ignoringOtherApps: true)
                settings()
            }
            store.permissions.presentPluginManagement = { [weak store] id in store?.showPluginAccess(id) }
            if let id = store.requestedPluginID { selection = id; store.requestedPluginID = nil }
        }
        .onChange(of: store.requestedPluginID) { _, id in
            if let id { selection = id; store.requestedPluginID = nil }
        }
        .onChange(of: marketplace.search) { _, _ in
            marketplace.selectedID = nil
            selection = "__store__"
        }
        .sheet(item: $store.accessSelection) { selection in
            PluginAccessView(pluginID: selection.id).environmentObject(store)
        }
        .alert("操作未完成", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("好") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    private var windowBackdrop: some View {
        ZStack {
            HStack(spacing: 0) {
                if !reduceTransparency {
                    PanelDesktopBackdrop().frame(width: PanelLayout.sidebarWidth)
                }
                Color(nsColor: .windowBackgroundColor)
            }
            if !reduceTransparency {
                let dark = colorScheme == .dark
                RadialGradient(colors: [Color(red: 0.81, green: 0.38, blue: 0.37).opacity(dark ? 0.27 : 0.15), .clear],
                               center: UnitPoint(x: 0.22, y: 0.04), startRadius: 0, endRadius: 440)
                RadialGradient(colors: [Color(red: 0.37, green: 0.36, blue: 0.76).opacity(dark ? 0.24 : 0.13), .clear],
                               center: UnitPoint(x: 0.17, y: 0.90), startRadius: 0, endRadius: 400)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: PanelLayout.sidebarTopClearance)
                .contentShape(Rectangle())
                .panelWindowDragArea()
                .accessibilityHidden(true)
            PanelSearchField(text: $marketplace.search)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .panelRegion("store.sidebar.search")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    navigationItem("插件商店", symbol: "storefront", id: "__store__")
                    Text("我的插件")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.top, 14)
                        .padding(.bottom, 4)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(store.installed) { plugin in
                        navigationItem(
                            store.presentation(for: plugin.manifest).name,
                            symbol: "puzzlepiece.extension",
                            id: plugin.id, icon: store.presentation(for: plugin.manifest).icon,
                            enabled: plugin.isEnabled
                        )
                        .contextMenu {
                            Button("权限与能力…") { store.showPluginAccess(plugin.id) }
                        }
                    }
                    if store.installed.isEmpty {
                        Text("安装的插件会显示在这里")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            .contentMargins(.bottom, 12, for: .scrollContent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(PanelSidebarSurface(reduceTransparency: reduceTransparency))
        .accessibilityElement(children: .contain)
        .panelRegion("panel.sidebar")
    }

    private func isSelected(_ id: String) -> Bool {
        if id == "__store__" { return selectedPlugin == nil }
        return selection == id
    }

    private func navigationItem(_ title: String, symbol: String, id: String, icon: PluginIcon? = nil, enabled: Bool = true) -> some View {
        let active = isSelected(id)
        return Button {
            if id == "__store__" {
                marketplace.search = ""
                marketplace.selectedID = nil
            }
            selection = id
        } label: {
            HStack(spacing: 10) {
                if let icon {
                    PluginIconView(icon: icon, size: 22).opacity(enabled ? 1 : 0.4)
                } else {
                    Image(systemName: symbol)
                        .foregroundStyle(Color.accentColor).frame(width: 22)
                }
                Text(title)
            }
                .font(.system(size: 13, weight: active ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(Color.primary.opacity(active ? 1 : 0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .contentShape(Rectangle())
                .background(
                    active ? Color.accentColor.opacity(0.13) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 9)
                )
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .panelRegion("navigation.\(id)")
    }
}
