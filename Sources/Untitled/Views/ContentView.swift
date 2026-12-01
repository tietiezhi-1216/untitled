import AppKit
import UntitledPluginSDK
import SwiftUI

package struct ContentView: View {
    @EnvironmentObject private var store: PluginStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewState private var selection: String
    @StateObject private var marketplace = PluginMarketplaceNavigation()

    package init(initialSelection: String = "__store__") {
        _selection = ViewState(wrappedValue: initialSelection)
    }

    private var selectedPlugin: InstalledPlugin? { store.installed.first { $0.id == selection } }

    private var sidebarSelection: Binding<String?> {
        Binding(get: { selectedPlugin?.id ?? "__store__" }, set: { value in
            // SwiftUI can temporarily clear the selection when reloading the list.
            guard let value else { return }
            if value == "__store__", selection != value {
                marketplace.search = ""
                marketplace.selectedID = nil
            }
            selection = value
        })
    }

    package var body: some View {
        NavigationSplitView {
            sidebar
                .toolbar(removing: .sidebarToggle)
                .panelHideTopScrollEdgeEffect()
                .navigationSplitViewColumnWidth(min: 200, ideal: PanelLayout.sidebarWidth, max: 260)
        } detail: {
            Group {
                if let plugin = selectedPlugin {
                    PluginWorkspaceView(pluginID: plugin.id).id(plugin.id)
                        .navigationTitle("")
                } else {
                    PluginStoreView(navigation: marketplace, usesWindowToolbar: true) { selection = $0 }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .panelHideTopScrollEdgeEffect()
            .panelRegion("panel.detail.column")
        }
        .panelHideWindowToolbarBackground()
        .panelHideTopScrollEdgeEffect()
        .navigationTitle("")
        .frame(minWidth: 880, minHeight: 580)
        .panelTranslucentWindowBackground(reduceTransparency: reduceTransparency)
        .background {
            PanelSeamlessWindowChrome()
                .allowsHitTesting(false)
        }
        .panelRegion("panel.root")
        #if DEBUG
        .transformPreference(PanelLayoutBoundsKey.self) { frames in
            // On macOS the split view hosts its columns separately. Their named
            // coordinates begin below the native toolbar; the outer SwiftUI
            // region reports its own origin. Translate, never resize, the root.
            if let root = frames["panel.root"], let detail = frames["panel.detail.column"],
               abs(detail.height - root.height) < 1 {
                frames["panel.root"] = CGRect(x: root.minX, y: detail.minY, width: root.width, height: root.height)
            }
        }
        #endif
        .coordinateSpace(name: PanelLayout.coordinateSpace)
        .onAppear { [weak store] in
            guard let store else { return }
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
            get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("好") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            Label("插件商店", systemImage: "storefront")
                .tag("__store__")
                .panelRegion("navigation.__store__")

            Section("我的插件") {
                ForEach(store.installed) { plugin in
                    let presentation = store.presentation(for: plugin.manifest)
                    Label(presentation.name, systemImage: availablePluginSymbol(presentation.icon?.symbol) ?? "puzzlepiece.extension")
                        .lineLimit(1)
                        .foregroundStyle(plugin.isEnabled ? .primary : .secondary)
                        .tag(plugin.id)
                        .help(presentation.name)
                        .contextMenu {
                            Button("权限与能力…") { store.showPluginAccess(plugin.id) }
                        }
                        .panelRegion("navigation.\(plugin.id)")
                }
                if store.installed.isEmpty {
                    Text("安装的插件会显示在这里")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            PanelSearchField(text: $marketplace.search, compact: true, inSidebar: true)
                .panelRegion("store.sidebar.search")
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SettingsLink {
                Label("应用设置", systemImage: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
            }
            .buttonStyle(PanelSidebarCapsuleButtonStyle())
            .help("应用设置（⌘,）")
            .panelRegion("sidebar.settings")
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .panelRegion("panel.sidebar")
    }
}
