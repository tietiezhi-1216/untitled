import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: PluginStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewState private var selection: String
    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .all
    @StateObject private var marketplace = PluginMarketplaceNavigation()

    init(initialSelection: String = "__store__") {
        _selection = ViewState(wrappedValue: initialSelection)
    }

    private var selectedPlugin: InstalledPlugin? {
        store.installed.first { $0.id == selection }
    }

    private var sidebarSelectionBinding: Binding<String?> {
        Binding(
            get: { selectedPlugin == nil ? "__store__" : selection },
            set: { newValue in
                let target = newValue ?? "__store__"
                if target == "__store__" {
                    marketplace.search = ""
                    marketplace.selectedID = nil
                }
                selection = target
            }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: PanelLayout.sidebarWidth, max: 260)
        } detail: {
            Group {
                if let plugin = selectedPlugin {
                    PluginWorkspaceView(pluginID: plugin.id).id(plugin.id)
                } else {
                    PluginStoreView(navigation: marketplace) { selection = $0 }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .background {
                if reduceTransparency {
                    selectedPlugin == nil ? PanelPalette.store(scheme) : PanelPalette.content(scheme)
                }
            }
        }
        .navigationTitle("")
        .frame(minWidth: 880, minHeight: 580)
        .background {
            if reduceTransparency {
                PanelPalette.window(scheme)
            }
        }
        .panelRegion("panel.root")
        #if DEBUG
        .transformPreference(PanelLayoutBoundsKey.self) { frames in
            if let root = frames["panel.root"],
               let sidebar = frames["panel.sidebar"],
               root.minY == 0, sidebar.minY > 0, abs(sidebar.height - root.height) < 1 {
                frames["panel.root"] = CGRect(x: root.minX, y: sidebar.minY, width: root.width, height: root.height)
            }
        }
        #endif
        .coordinateSpace(name: PanelLayout.coordinateSpace)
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
            if let id = store.requestedPluginID { selection = id; store.requestedPluginID = nil }
        }
        .onChange(of: store.requestedPluginID) { _, id in
            if let id { selection = id; store.requestedPluginID = nil }
        }
        .onChange(of: marketplace.search) { _, _ in
            marketplace.selectedID = nil
            selection = "__store__"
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

    private var sidebar: some View {
        List(selection: sidebarSelectionBinding) {
            Label("插件商店", systemImage: "storefront")
                .font(.system(size: 13, weight: selectedPlugin == nil ? .semibold : .medium))
                .tag("__store__")
                .panelRegion("navigation.__store__")

            Section("我的插件") {
                ForEach(store.installed) { plugin in
                    let presentation = store.presentation(for: plugin.manifest)
                    Label(presentation.name, systemImage: presentation.icon?.symbol ?? "puzzlepiece.extension")
                        .font(.system(size: 13, weight: selection == plugin.id ? .semibold : .medium))
                        .lineLimit(1)
                        .foregroundStyle(plugin.isEnabled ? .primary : .secondary)
                        .tag(plugin.id)
                        .help(presentation.name)
                        .panelRegion("navigation.\(plugin.id)")
                }
                if store.installed.isEmpty {
                    Text("安装的插件会显示在这里")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            PanelSearchField(text: $marketplace.search, compact: true)
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .panelRegion("store.sidebar.search")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SettingsLink {
                Label("应用设置", systemImage: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .panelGlassButton(capsule: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .help("应用设置（⌘,）")
            .panelRegion("panel.settings")
        }
        .panelRegion("panel.sidebar")
    }
}
