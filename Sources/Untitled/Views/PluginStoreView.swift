import AppKit
import UntitledPluginSDK
import SwiftUI
import UniformTypeIdentifiers

enum PluginStoreSort: String, CaseIterable { case catalog = "默认顺序", name = "名称", recent = "最近安装" }

@MainActor final class PluginMarketplaceNavigation: ObservableObject {
    @Published var search = ""
    @Published var selectedID: String?
    @Published var sort = PluginStoreSort.catalog
    @Published var onlyUninstalled = false
}

struct PluginStoreItem: Identifiable {
    let id: String
    let entry: CatalogEntry?
    let plugin: InstalledPlugin?
    let presentation: PluginPresentation
    let author: String
    var prefersInstalledVersion = false
    var version: String {
        if prefersInstalledVersion, let plugin { return plugin.manifest.version }
        return entry?.version ?? plugin?.manifest.version ?? ""
    }
    var hasUpdate: Bool {
        guard let entry, let plugin, let latest = Version(entry.version), let current = Version(plugin.manifest.version) else { return false }
        return latest > current
    }
    @MainActor static func installed(_ plugin: InstalledPlugin, store: PluginStore) -> Self {
        Self(id: plugin.id, entry: store.catalog.first { $0.id == plugin.id }, plugin: plugin,
             presentation: store.presentation(for: plugin.manifest), author: plugin.manifest.author, prefersInstalledVersion: true)
    }
}

struct PluginStoreView: View {
    @EnvironmentObject private var store: PluginStore
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var navigation: PluginMarketplaceNavigation
    var usesWindowToolbar = false
    let selectPlugin: (String) -> Void

    private var allItems: [PluginStoreItem] {
        store.catalog.map { entry in
            PluginStoreItem(id: entry.id, entry: entry, plugin: store.installed.first { $0.id == entry.id },
                            presentation: store.presentation(for: entry), author: entry.author)
        }
    }

    private var items: [PluginStoreItem] {
        let filtered = allItems.filter { item in
            (!navigation.onlyUninstalled || item.plugin == nil) &&
                (navigation.search.isEmpty || [item.presentation.name, item.presentation.summary, item.author, (item.entry?.name ?? "")]
                    .contains { $0.localizedCaseInsensitiveContains(navigation.search) })
        }
        switch navigation.sort {
        case .catalog: return filtered
        case .name: return filtered.sorted { $0.presentation.name.localizedStandardCompare($1.presentation.name) == .orderedAscending }
        case .recent: return filtered.sorted {
            let left = $0.plugin?.installedAt ?? .distantPast, right = $1.plugin?.installedAt ?? .distantPast
            if left != right { return left > right }
            return $0.presentation.name.localizedStandardCompare($1.presentation.name) == .orderedAscending
        }
        }
    }

    private var title: String {
        if !navigation.search.isEmpty { return "“\(navigation.search)”的搜索结果" }
        return "插件商店"
    }

    var body: some View {
        Group {
            if let selectedID = navigation.selectedID, let item = allItems.first(where: { $0.id == selectedID }) {
                PluginStoreDetailView(item: item, showsSettings: true, usesWindowToolbar: usesWindowToolbar,
                                      goBack: { navigation.selectedID = nil }, openPlugin: openPlugin)
            } else {
                storeContent
            }
        }
        .task { if store.catalog.isEmpty { await store.refreshCatalog() } }
        .onChange(of: navigation.search) { _, _ in navigation.selectedID = nil }
    }

    @ViewBuilder private var storeContent: some View {
        if usesWindowToolbar {
            marketplace
                .navigationTitle(title)
                .panelHideTopScrollEdgeEffect()
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Menu {
                            filterMenuContent
                        } label: {
                            Label("筛选", systemImage: "line.3.horizontal.decrease")
                        }
                        .menuIndicator(.hidden)
                        .help("筛选与排序")

                        Button("刷新商店", systemImage: "arrow.clockwise") {
                            Task { await store.refreshCatalog() }
                        }
                        .disabled(store.isRefreshing)
                        .help("刷新商店")

                        Button("从 ZIP 安装…", systemImage: "square.and.arrow.down", action: importPackage)
                            .disabled(store.isInstalling)
                            .help("从 ZIP 安装…")

                        Button("应用设置", systemImage: "gearshape") {
                            openSettings()
                        }
                        .help("应用设置（⌘,）")
                    }
                    .panelUnifiedToolbarGroup()
                }
        } else {
            marketplace
        }
    }

    private func openPlugin(_ id: String) {
        navigation.selectedID = nil
        selectPlugin(id)
    }

    @ViewBuilder private var filterMenuContent: some View {
        Picker("排序", selection: $navigation.sort) {
            ForEach(PluginStoreSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Toggle("仅显示未安装", isOn: $navigation.onlyUninstalled)
        Divider()
        Link("开发插件", destination: HostInfo.repository.appendingPathComponent("tree/main/Plugins"))
    }

    private var filterMenu: some View {
        Menu {
            filterMenuContent
        } label: {
            Label("筛选", systemImage: "line.3.horizontal.decrease")
                .font(.system(size: 13, weight: .medium))
        }
        .menuStyle(.button)
        .panelGlassButton(capsule: true)
        .fixedSize()
        .help("筛选与排序")
        .panelRegion("store.filter")
    }

    private var refreshButton: some View {
        Button {
            Task { await store.refreshCatalog() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .panelGlassButton(circular: true)
        .disabled(store.isRefreshing)
        .help("刷新商店")
        .accessibilityLabel("刷新商店")
    }

    private var importButton: some View {
        Button(action: importPackage) {
            Image(systemName: "square.and.arrow.down")
        }
        .panelGlassButton(circular: true)
        .disabled(store.isInstalling)
        .help("从 ZIP 安装…")
        .accessibilityLabel("从 ZIP 安装插件")
    }

    private var settingsLink: some View {
        SettingsLink {
            Image(systemName: "gearshape")
        }
        .panelGlassButton(circular: true)
        .help("应用设置（⌘,）")
        .accessibilityLabel("应用设置")
        .panelRegion("panel.settings")
    }

    private var marketplace: some View {
        let visible = items
        let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return VStack(spacing: 0) {
            if !usesWindowToolbar {
                HStack(alignment: .center, spacing: 16) {
                    Text(title)
                        .font(.system(size: 26, weight: .bold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .panelWindowDragArea()
                        .panelRegion("panel.title")
                    PanelGlassContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            filterMenu
                            refreshButton
                            importButton
                            settingsLink
                        }
                    }
                }
                .padding(.horizontal, PanelLayout.contentInset)
                .padding(.top, 20)
                .padding(.bottom, 16)
                .panelRegion("panel.header")

                Divider().opacity(0.55).padding(.bottom, 12)
            }

            if let error = store.catalogError {
                HStack(spacing: 12) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") { Task { await store.refreshCatalog() } }
                        .panelGlassButton(capsule: true)
                }
                .padding(.horizontal, PanelLayout.contentInset)
                .padding(.top, usesWindowToolbar ? 12 : 0)
                .padding(.bottom, 12)
            }

            PanelGalleryScroll(leadingInset: PanelLayout.contentInset, trailingInset: PanelLayout.contentInset + scrollerWidth) {
                LazyVGrid(columns: [GridItem(.flexible(minimum: 250), spacing: 18), GridItem(.flexible(minimum: 250))],
                          alignment: .leading, spacing: 12) {
                    ForEach(visible) { item in
                        PluginStoreCard(item: item, openPlugin: openPlugin) { navigation.selectedID = item.id }
                    }
                }
                .padding(.top, usesWindowToolbar ? 12 : 0)
                .padding(.bottom, 20)
            }
            .panelRegion("store.gallery")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if store.isRefreshing && store.catalog.isEmpty {
                    ProgressView("正在加载插件…")
                } else if visible.isEmpty {
                    ContentUnavailableView(
                        navigation.search.isEmpty ? "暂无插件" : "没有找到插件",
                        systemImage: "magnifyingglass",
                        description: Text(navigation.search.isEmpty ? "可点击右上角导入插件 ZIP 包。" : "试试其他关键词。")
                    )
                }
            }
        }
    }

    private func importPackage() {
        let panel = NSOpenPanel()
        panel.title = "选择插件 ZIP 包"
        panel.allowedContentTypes = [.zip]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await store.importPackage(url) }
        }
    }
}

private struct PluginStoreCard: View {
    @EnvironmentObject private var store: PluginStore
    @ViewState private var isAcquiring = false
    @ViewState private var hovered = false
    let item: PluginStoreItem
    let openPlugin: (String) -> Void
    let select: () -> Void

    private var actionTitle: String { item.hasUpdate ? "更新" : (item.plugin == nil ? "获取" : "打开") }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: select) {
                HStack(alignment: .top, spacing: 12) {
                    PanelPluginSymbolIcon(icon: item.presentation.icon, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.presentation.name).font(.headline).lineLimit(1)
                        Text(item.presentation.summary)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                            .panelRegion("store.card.\(item.id).summary")
                        Text(item.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("查看插件详情")
            .panelRegion("store.card.\(item.id).identity")

            VStack(spacing: 5) {
                Button {
                    if let entry = item.entry, item.plugin == nil || item.hasUpdate {
                        isAcquiring = true
                        Task {
                            await store.install(entry)
                            isAcquiring = false
                        }
                    } else {
                        openPlugin(item.id)
                    }
                } label: {
                    Group {
                        if isAcquiring { ProgressView().controlSize(.small) }
                        else { Text(actionTitle).font(.callout.weight(.semibold)).foregroundStyle(Color.accentColor) }
                    }
                    .frame(width: 58, height: 28)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain).disabled(store.isInstalling)
                .accessibilityLabel("\(actionTitle)\(item.presentation.name)")
                .panelRegion("store.card.\(item.id).action")
                if let plugin = item.plugin {
                    Text(plugin.isEnabled ? "已安装" : "已停用")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(hovered ? 0.075 : 0.05), in: RoundedRectangle(cornerRadius: 12))
        .onHover { hovered = $0 }
        .panelRegion("store.card.\(item.id)")
    }
}
