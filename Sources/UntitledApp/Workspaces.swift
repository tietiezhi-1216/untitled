import AppKit
import SwiftUI
import UntitledCore

struct ShortcutsWorkspaceView: View {
    @EnvironmentObject private var store: AppStore
    @ViewState private var editingCommand: AppCommand?
    @ViewState private var isCreatingNew = false

    private var customCommands: [AppCommand] {
        store.commands(for: .shortcuts)
    }

    var body: some View {
        FeaturePageScaffold(spacing: 8) {
            FeaturePageHeader(
                title: FeatureID.shortcuts.title,
                summary: FeatureID.shortcuts.subtitle
            ) {
                Button {
                    isCreatingNew = true
                    editingCommand = AppCommand(featureID: .shortcuts, title: "", action: .openApplication)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                        Text("新建指令")
                    }
                }
                .panelGlassCapsuleButton(prominent: true)
            }
        } content: {
            Form {
            Section {
                Toggle(
                    "暂停全部全局快捷键",
                    isOn: Binding(get: { store.hotKeysPaused }, set: { store.setHotKeysPaused($0) })
                )
                Toggle(
                    "冲突时优先响应 Untitled 快捷键",
                    isOn: Binding(
                        get: { store.priorityHotKeysEnabled },
                        set: { store.setPriorityHotKeysEnabled($0) }
                    )
                )
                if let status = store.priorityHotKeyStatus {
                    Text(status).font(.caption).foregroundStyle(store.priorityHotKeyRecoveryNeeded ? .orange : .secondary)
                }
                if store.shortcutRecoveryNeeded {
                    HStack {
                        Text("部分全局快捷键（优先模式、单修饰键或侧键）需要辅助功能权限。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button(store.permissions.hasShortcutRoutingAccess() ? "重试注册" : "前往授权") {
                            if store.permissions.hasShortcutRoutingAccess() {
                                store.retryHotKeys()
                            } else {
                                store.permissions.revealShortcutRoutingPermissions()
                            }
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("全局调度")
            } footer: {
                Text("各内置功能的专属快捷键请在对应功能页面内配置；优先响应、单修饰键和鼠标侧键需要 macOS「辅助功能」权限。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                if customCommands.isEmpty {
                    Text("还没有自定义快捷指令。点击下方按钮添加打开应用、网址或系统快捷指令。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(customCommands) { command in
                        HStack(spacing: 12) {
                            Image(systemName: store.presentation(for: command.action).symbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.title(for: command))
                                    .font(.callout.weight(.medium))
                                if !command.target.isEmpty {
                                    Text(command.target)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                if let error = store.hotKeyErrors[command.id] {
                                    Text(error).font(.caption).foregroundStyle(.red)
                                }
                            }
                            Spacer()
                            if let key = command.hotKey {
                                Text(key.display)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                            }
                            Button("运行") { store.run(command) }
                                .controlSize(.small)
                            Button("编辑") {
                                isCreatingNew = false
                                editingCommand = command
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                store.deleteCommand(command.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 2)
                    }
                }

                Button {
                    isCreatingNew = true
                    editingCommand = AppCommand(featureID: .shortcuts, title: "", action: .openApplication)
                } label: {
                    Label("新建快捷指令", systemImage: "plus")
                }
            } header: {
                Text("自定义指令")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .panelUnifiedOverlayScrollbar()
        }
        .sheet(item: $editingCommand) { command in
            CommandEditor(
                featureID: .shortcuts,
                command: command,
                actions: [.openApplication, .openURL, .runShortcut, .showMainWindow],
                isNew: isCreatingNew
            )
            .environmentObject(store)
        }
    }
}

struct PermissionsWorkspaceView: View {
    @ObservedObject var permissions: HostPermissionCenter

    var body: some View {
        FeaturePageScaffold(spacing: 8) {
            FeaturePageHeader(
                title: "系统权限",
                summary: "集中管理 macOS 系统授权，所有模块按需检查与触发"
            ) {
                Button {
                    Task { await permissions.refreshForDisplay() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text("刷新状态")
                    }
                }
                .panelGlassCapsuleButton()
            }
        } content: {
            Form {
            if let request = permissions.pendingRequest {
                Section {
                    let missing = request.permissions.contains { permissions.status($0) != .authorized }
                    HStack {
                        Image(systemName: missing ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(missing ? .orange : .green)
                        Text(missing ? "「\(request.name)」需要以下系统权限" : "已就绪，请返回「\(request.name)」重试")
                            .font(.callout)
                        Spacer()
                        Button("关闭") { permissions.pendingRequest = nil }
                            .controlSize(.small)
                    }
                }
            }

            Section("系统授权") {
                ForEach(permissions.drivers, id: \.descriptor.id) { driver in
                    PermissionRowView(permissions: permissions, descriptor: driver.descriptor)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .panelUnifiedOverlayScrollbar()
        }
        .task { await permissions.refreshForDisplay() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await permissions.refreshForDisplay() }
        }
    }
}

private struct PermissionRowView: View {
    @ObservedObject var permissions: HostPermissionCenter
    let descriptor: HostPermissionDescriptor

    var body: some View {
        let status = permissions.status(descriptor.id)
        let needed = status != .authorized && permissions.pendingRequest?.permissions.contains(descriptor.id) == true

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: descriptor.symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(needed ? Color.accentColor : Color.secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(descriptor.title)
                        .font(.callout.weight(.medium))
                    Text(descriptor.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(status.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(status == .authorized ? .green : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (status == .authorized ? Color.green : Color.primary).opacity(0.1),
                        in: Capsule()
                    )

                if status == .notDetermined || status == .notGranted, permissions.messages[descriptor.id] == nil {
                    Button(permissions.requesting == descriptor.id ? "请求中" : "授权") {
                        Task { await permissions.request(descriptor.id) }
                    }
                    .controlSize(.small)
                    .disabled(permissions.requesting != nil)
                } else {
                    Button("系统设置") { permissions.openSettings(descriptor.id) }
                        .controlSize(.small)
                }
            }

            if let message = permissions.messages[descriptor.id] {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 34)
            }
        }
        .padding(.vertical, 2)
    }
}

struct SettingsWorkspaceView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var permissions: HostPermissionCenter
    var showsHeader: Bool = true
    @StateObject private var softwareUpdate = HostSoftwareUpdate()
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @AppStorage("pageTransitionStyle") private var transitionStyle: PageTransitionStyle = .fade

    var body: some View {
        if showsHeader {
            FeaturePageScaffold(spacing: 8) {
                FeaturePageHeader(
                    title: "设置",
                    summary: "功能模块开关、外观动效与软件更新"
                )
            } content: {
                settingsForm
            }
        } else {
            settingsForm
        }
    }

    private var settingsForm: some View {
        Form {
            Section {
                ForEach(FeatureID.allCases) { feature in
                    HStack(spacing: 12) {
                        Image(systemName: feature.symbol)
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(feature.title)
                                .font(.callout.weight(.medium))
                            Text(feature.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { store.isEnabled(feature) },
                                set: { store.setEnabled(feature, $0) }
                            )
                        )
                        .toggleStyle(.switch)
                        .labelsHidden()
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("功能模块")
            } footer: {
                Text("左侧边栏仅显示已启用的功能；停用后将立即释放该模块的快捷键与后台资源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("主题", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                Picker("页面切换动画", selection: $transitionStyle) {
                    ForEach(PageTransitionStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
            } header: {
                Text("外观与动效")
            } footer: {
                Text(transitionStyle.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("软件更新") {
                HostSoftwareUpdateView(update: softwareUpdate)
            }

            Section("关于") {
                LabeledContent("应用", value: HostInfo.name)
                LabeledContent(
                    "版本",
                    value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                        ?? HostInfo.version
                )
                Link("GitHub 仓库", destination: HostInfo.repository)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .panelUnifiedOverlayScrollbar()
        .onAppear {
            softwareUpdate.prepareForQuit = { [weak store] in await store?.prepareForQuit() ?? true }
            softwareUpdate.restoreAfterQuitFailed = { [weak store] in store?.cancelPreparedQuit() }
        }
    }
}
