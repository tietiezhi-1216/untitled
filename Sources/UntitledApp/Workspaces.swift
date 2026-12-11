import AppKit
import SwiftUI
import UntitledCore

struct ShortcutsWorkspaceView: View {
    @EnvironmentObject private var store: AppStore
    @ViewState private var editingCommand: AppCommand?
    @ViewState private var isCreatingNew = false
    @ViewState private var shortcutError: String?

    private var customCommands: [AppCommand] {
        store.commands(for: .shortcuts)
    }

    private var builtInFeaturesWithCommands: [FeatureID] {
        FeatureID.allCases.filter { $0 != .shortcuts && !store.commands(for: $0).isEmpty }
    }

    var body: some View {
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
                Text("优先响应、单修饰键（如右 ⌘）和鼠标侧键需要 macOS「辅助功能」权限。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(builtInFeaturesWithCommands) { feature in
                let enabled = store.isEnabled(feature)
                Section {
                    ForEach(store.commands(for: feature)) { command in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.title(for: command))
                                    .font(.callout.weight(.medium))
                                if let message = store.hotKeyErrors[command.id] {
                                    Text(message).font(.caption).foregroundStyle(.red)
                                }
                            }
                            Spacer(minLength: 8)
                            ShortcutRecorder(
                                hotKey: Binding(
                                    get: { command.hotKey },
                                    set: { updateBuiltInHotKey($0, for: command) }
                                ),
                                error: $shortcutError,
                                allowedInputs: feature.allowedShortcutInputs
                            )
                            .frame(width: 170, height: 26)
                            .disabled(!enabled)
                            Button("清除") {
                                updateBuiltInHotKey(nil, for: command)
                            }
                            .controlSize(.small)
                            .disabled(!enabled || command.hotKey == nil)
                        }
                    }
                    if let shortcutError {
                        Text(shortcutError).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text(feature.title)
                        if !enabled {
                            Text("（已停用）").foregroundStyle(.secondary)
                        }
                    }
                }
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

    private func updateBuiltInHotKey(_ key: HotKey?, for command: AppCommand) {
        var updated = command
        updated.hotKey = key
        updated.isEnabled = true
        do {
            try store.updateCommand(updated)
            shortcutError = nil
        } catch {
            shortcutError = error.localizedDescription
        }
    }
}

struct PermissionsWorkspaceView: View {
    @ObservedObject var permissions: HostPermissionCenter

    var body: some View {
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
    @ObservedObject var permissions: HostPermissionCenter
    @StateObject private var softwareUpdate = HostSoftwareUpdate()
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @AppStorage("pageTransitionStyle") private var transitionStyle: PageTransitionStyle = .verticalSlide

    var body: some View {
        Form {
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
    }
}
