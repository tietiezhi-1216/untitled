import SwiftUI
import UntitledPluginSDK

struct PluginStoreDetailView: View {
    @EnvironmentObject private var store: PluginStore
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openURL) private var openURL
    @ViewState private var tab = "说明"
    @ViewState private var readme: String?
    @ViewState private var isLoading = false
    @ViewState private var loadError: String?
    @ViewState private var confirmUninstall = false
    let item: PluginStoreItem
    var showsSettings = false
    var usesWindowToolbar = false
    let goBack: () -> Void
    let openPlugin: (String) -> Void

    private var installed: InstalledPlugin? { store.installed.first { $0.id == item.id } }
    private var hasUpdate: Bool {
        guard let entry = item.entry, let installed, let latest = Version(entry.version), let current = Version(installed.manifest.version) else { return false }
        return latest > current
    }

    var body: some View {
        Group {
            if usesWindowToolbar {
                detailContent
                    .navigationTitle("")
                    .panelHideTopScrollEdgeEffect()
                    .toolbar {
                        ToolbarItem(placement: .navigation) {
                            Button(action: goBack) {
                                Label("返回", systemImage: "chevron.left")
                            }
                            .help("返回插件商店")
                        }
                        ToolbarItemGroup(placement: .primaryAction) {
                            if showsSettings {
                                Button("应用设置", systemImage: "gearshape") {
                                    openSettings()
                                }
                                .help("应用设置（⌘,）")
                            }
                            Button("源码", systemImage: "arrow.up.right") {
                                openURL(item.presentation.repository)
                            }
                            .help("前往源码仓库")
                            if installed != nil {
                                Menu {
                                    Button("卸载插件…", role: .destructive) { confirmUninstall = true }
                                } label: {
                                    Label("插件管理", systemImage: "ellipsis")
                                }
                                .menuIndicator(.hidden)
                                .help("插件管理")
                            }
                        }
                        .panelUnifiedToolbarGroup()
                    }
            } else {
                detailContent
            }
        }
    }

    private var backButton: some View {
        Button(action: goBack) { Label("返回", systemImage: "chevron.left") }
            .panelGlassButton(capsule: true)
    }

    private var settingsButton: some View {
        SettingsLink { Image(systemName: "gearshape") }
            .panelGlassButton(circular: true)
            .help("应用设置（⌘,）")
            .accessibilityLabel("应用设置")
    }

    private var sourceLink: some View {
        Link(destination: item.presentation.repository) {
            Label("源码", systemImage: "arrow.up.right")
        }
        .panelGlassButton(capsule: true)
    }

    private var managementMenu: some View {
        Menu {
            Button("卸载插件…", role: .destructive) { confirmUninstall = true }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .panelGlassButton(circular: true)
        .fixedSize()
        .help("插件管理")
        .accessibilityLabel("插件管理")
    }

    private var detailContent: some View {
        VStack(spacing: 0) {
            if !usesWindowToolbar {
                PanelGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        backButton
                        Spacer()
                        if showsSettings { settingsButton }
                        sourceLink
                        if installed != nil { managementMenu }
                    }
                }
                .font(.callout)
                .padding(.horizontal, PanelLayout.contentInset)
                .padding(.top, 16)
                .padding(.bottom, 12)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .center, spacing: 20) {
                        PanelPluginSymbolIcon(icon: item.presentation.icon, size: 72)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.presentation.name)
                                .font(.system(size: 24, weight: .bold))
                                .lineLimit(1)
                            Text(item.presentation.summary)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Text(item.author)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        PanelGlassContainer(spacing: 10) {
                            HStack(spacing: 10) {
                                if let installed {
                                    if hasUpdate, let entry = item.entry {
                                        Button("更新") { Task { await store.install(entry) } }
                                            .panelGlassButton(prominent: true, capsule: true)
                                            .disabled(store.isInstalling)
                                    }
                                    Button("打开插件") { openPlugin(item.id) }
                                        .panelGlassButton(prominent: !hasUpdate, capsule: true)
                                    Toggle("启用", isOn: Binding(get: { installed.isEnabled }, set: { store.setEnabled($0, pluginID: item.id) }))
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                        .labelsHidden()
                                        .help(installed.isEnabled ? "停用插件" : "启用插件")
                                        .accessibilityLabel("启用插件")
                                } else if let entry = item.entry {
                                    Button("安装") { Task { await store.install(entry) } }
                                        .panelGlassButton(prominent: true, capsule: true)
                                        .disabled(store.isInstalling)
                                }
                                if store.isInstalling { ProgressView().controlSize(.small) }
                            }
                        }
                        .fixedSize()
                        .panelRegion("store.detail.actions")
                    }

                    metadataStrip

                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Picker("插件详情", selection: $tab) {
                                Text("说明").tag("说明")
                                Text("信息").tag("信息")
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 160)
                            Spacer()
                        }

                        Divider().opacity(0.45)

                        Group {
                            if tab == "信息" {
                                information
                            } else if isLoading {
                                ProgressView("正在加载说明…")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 40)
                            } else if let readme, !readme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                PluginReadmeView(markdown: readme, repository: item.presentation.repository, readmeURL: item.presentation.readmeURL)
                            } else {
                                VStack(alignment: .leading, spacing: 14) {
                                    Text(loadError ?? "这个版本尚未提供说明文档。")
                                        .foregroundStyle(.secondary)
                                    if loadError != nil {
                                        Button("重新加载") { Task { await loadDocumentation() } }
                                            .panelGlassButton(capsule: true)
                                    }
                                    Link("前往源码仓库", destination: item.presentation.repository)
                                }
                                .font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .panelRegion("store.detail.documentation")
                }
                .padding(.horizontal, PanelLayout.contentInset)
                .padding(.top, usesWindowToolbar ? 16 : 8)
                .padding(.bottom, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollContentBackground(.hidden)
            .panelHideTopScrollEdgeEffect()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: item.id + item.version) { await loadDocumentation() }
        .confirmationDialog("卸载「\(item.presentation.name)」？", isPresented: $confirmUninstall) {
            Button("卸载", role: .destructive) {
                store.uninstall(item.id)
                if item.entry == nil { goBack() }
            }
        } message: { Text("将移除插件的本地配置，并释放它的快捷键。") }
    }

    private var metadataStrip: some View {
        let statusText = installed.map { $0.isEnabled ? "已启用" : "已停用" } ?? "未安装"
        let versionText = if let installed, hasUpdate {
            "v\(item.version)（当前 v\(installed.manifest.version)）"
        } else {
            "v\(item.version)"
        }
        return HStack(spacing: 0) {
            metadataCell("版本", versionText)
            metadataDivider
            metadataCell("作者", item.author)
            metadataDivider
            metadataCell("状态", statusText)
            if let installed {
                metadataDivider
                metadataCell("最低宿主", installed.manifest.minimumHostVersion)
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
    }

    private var metadataDivider: some View {
        Divider()
            .frame(height: 28)
            .opacity(0.45)
    }

    private func metadataCell(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)
    }

    private var information: some View {
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 16) {
            infoRow("作者", item.author)
            infoRow("插件标识", item.id)
            infoRow("版本", item.version)
            if let installed {
                infoRow("已安装版本", installed.manifest.version)
                infoRow("最低宿主", installed.manifest.minimumHostVersion)
                infoRow("状态", installed.isEnabled ? "已启用" : "已停用")
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(.secondary); Text(value) }
    }

    private func loadDocumentation() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            if let entry = item.entry, !item.prefersInstalledVersion || entry.version == installed?.manifest.version {
                readme = try await store.documentation(for: entry)
            }
            else { readme = installed?.readme }
        } catch is CancellationError { }
        catch { if !Task.isCancelled { loadError = "无法加载说明：\(error.localizedDescription)" } }
    }
}
