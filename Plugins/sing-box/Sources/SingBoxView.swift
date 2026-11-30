import SwiftUI
import UntitledPluginSDK

struct SingBoxView: View {
    @ObservedObject var model: SingBoxController
    @ViewState private var editor: Editor?
    @ViewState private var deleting: SingBoxProfile?
    @ViewState private var detail: ProfileDetail?
    @ViewState private var groupID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            connection
            if let detail, let profile = model.profiles.first(where: { $0.id == detail.profileID }) {
                nodeList(detail, profile: profile)
            } else {
                configurations
            }
            if let message = model.message {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(maxWidth: 660, alignment: .leading)
        .sheet(item: $editor) { item in
            SingBoxEditor(item: item) { name, configuration in
                if let profile = item.profile { try model.rename(profile.id, name: name) }
                else { try model.add(name: name, configuration: configuration) }
            }
        }
        .confirmationDialog("删除这套配置？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { profile in
            Button("删除配置", role: .destructive) { model.report { try model.delete(profile.id) } }
        } message: { profile in
            Text("「\(profile.name)」会从此 Mac 上移除。如果它正在使用，代理也会停止。")
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: model.phase == .running ? "point.3.connected.trianglepath.dotted" : "network")
                    .font(.title3).foregroundStyle(model.phase == .running ? Color.green : Color.secondary)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(status).font(.headline)
                    Text("HTTP / SOCKS5 · 127.0.0.1:18178")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button(buttonTitle) { model.report { try model.toggle() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.phase == .stopping || (model.phase == .off && model.selected == nil))
            }
            Divider()
            Toggle("替换 macOS 系统代理", isOn: Binding(get: { model.useSystemProxy }, set: { model.setUseSystemProxy($0) }))
                .toggleStyle(.switch)
                .disabled(model.phase != .off)
            Text("默认只提供本机代理。勾选后才替换 macOS 系统代理，关闭代理时恢复。不使用 TUN。")
                .font(.caption).foregroundStyle(.secondary)
            if model.recoveryPending && model.phase == .off {
                Button("恢复原系统代理", action: model.restoreInteractively)
            }
            Divider()
            lanSharing
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var lanSharing: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle("局域网共享（仅本次）", isOn: Binding(get: { model.lanInterface != nil }, set: { model.setLANSharing($0) }))
                .toggleStyle(.switch)
                .disabled(model.phase != .off)
            if let session = model.activeLAN {
                SingBoxLANDetails(session: session).id(session.id)
            } else if let interface = model.lanInterface, model.phase == .off {
                if model.lanInterfaces.count > 1 {
                    Picker("共享地址", selection: Binding(get: { model.lanInterface }, set: { model.selectLANInterface($0) })) {
                        ForEach(model.lanInterfaces) { item in
                            Text("\(item.address) · \(item.device)").tag(Optional(item))
                        }
                    }
                } else {
                    Text("共享地址：\(interface.address):\(SingBoxConfiguration.port)")
                        .font(.system(.caption, design: .monospaced))
                }
                Text("启动代理后，同一 IPv4 子网的设备可凭用户名和密码连接。请只在可信网络使用。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("默认关。请在代理关闭时打开此开关，再启动代理；关闭代理会结束共享。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var configurations: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("配置").font(.headline)
                Spacer()
                Button("粘贴配置…", systemImage: "plus") { editor = Editor(profile: nil) }
                    .disabled(model.profiles.count >= SingBoxProfiles.limit)
            }
            if model.profiles.isEmpty {
                Text("还没有配置。粘贴一份完整的 sing-box JSON 即可开始。")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.profiles) { profile in
                        profileRow(profile)
                        if profile.id != model.profiles.last?.id { Divider() }
                    }
                }
            }
        }
    }

    private func profileRow(_ profile: SingBoxProfile) -> some View {
        let selected = profile.id == model.selected
        return HStack(spacing: 8) {
            Button {
                model.report {
                    let groups = try model.nodeGroups(for: profile.id)
                    groupID = groups.first?.id
                    detail = ProfileDetail(profileID: profile.id, groups: groups)
                }
            } label: {
                HStack {
                    Label(profile.name, systemImage: selected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Menu {
                if !selected { Button("使用此配置") { model.report { try model.select(profile.id) } } }
                Button("重命名…") { editor = Editor(profile: profile) }
                Button("删除…", role: .destructive) { deleting = profile }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("管理 \(profile.name)")
        }
        .padding(.vertical, 7)
        .disabled(model.busy)
    }

    private struct ProfileDetail {
        let profileID: UUID
        let groups: [SingBoxNodeGroup]
    }

    private func nodeList(_ detail: ProfileDetail, profile: SingBoxProfile) -> some View {
        let canProbe = model.canProbe(profile: profile.id)
        let selected = model.selected == profile.id
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button("返回", systemImage: "chevron.left") {
                    self.detail = nil
                }
                Text(profile.name).font(.headline).lineLimit(1)
                Spacer()
                if selected { Label("当前配置", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary) }
                else {
                    Button("使用此配置") { model.report { try model.select(profile.id) } }
                        .disabled(model.busy)
                }
            }
            Divider()
            if detail.groups.count > 1 {
                Picker("节点组", selection: $groupID) {
                    ForEach(detail.groups) { group in Text(group.title).tag(Optional(group.id)) }
                }
            } else {
                Text("节点").font(.headline)
            }
            if !canProbe && !detail.groups.isEmpty {
                Text("启用此配置的代理后可测速。节点选择可以提前保存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if canProbe, let message = model.nodeMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
            if let group = detail.groups.first(where: { $0.id == groupID }) {
                let current = model.chosenNode(for: group, profile: profile.id)
                LazyVStack(spacing: 0) {
                    ForEach(group.tags, id: \.self) { tag in
                        nodeRow(tag, group: group, profile: profile.id, canProbe: canProbe, selected: group.selectable && tag == current)
                        Divider()
                    }
                }
            } else {
                Text("这套配置没有可显示的出站节点。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func nodeRow(_ tag: String, group: SingBoxNodeGroup, profile: UUID, canProbe: Bool, selected: Bool) -> some View {
        let region = SingBoxNodeRegion.infer(from: tag)
        return HStack(spacing: 8) {
            Button {
                model.report { try model.chooseNode(tag, group: group, profile: profile) }
            } label: {
                HStack(spacing: 8) {
                    Group {
                        if let region { Text(verbatim: region.flag).accessibilityLabel(region.name) }
                        else { Image(systemName: "globe").foregroundStyle(.secondary).accessibilityLabel("地区未知") }
                    }.frame(width: 22)
                    Text(verbatim: tag).lineLimit(1)
                    if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!group.selectable || model.busy || model.switchingNode)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if canProbe {
                if model.probingNode == tag { ProgressView().controlSize(.small).accessibilityLabel("正在测速") }
                if let result = model.nodeDelays[tag] {
                    switch result {
                    case .milliseconds(let delay): Text("\(delay) ms").monospacedDigit().foregroundStyle(.secondary)
                    case .unavailable: Text("未连通").foregroundStyle(.secondary)
                    }
                }
                Button("测速") { model.probeNode(tag, profile: profile) }
                    .disabled(model.probingNode != nil)
                    .accessibilityLabel("测速：\(tag)")
            }
        }
        .padding(.vertical, 5)
    }

    private var status: String {
        switch model.phase {
        case .off: "代理未开启"
        case .starting: "正在启动代理…"
        case .running: "代理已开启"
        case .stopping: "正在关闭代理…"
        }
    }
    private var buttonTitle: String {
        switch model.phase {
        case .off: "开启代理"
        case .starting: "取消"
        case .running, .stopping: "关闭代理"
        }
    }

    fileprivate struct Editor: Identifiable {
        let id = UUID()
        let profile: SingBoxProfile?
    }
}

private struct SingBoxLANDetails: View {
    let session: SingBoxLANSession
    @ViewState private var showPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("HTTP / SOCKS5 · \(session.interface.address):\(SingBoxConfiguration.port)")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Text("用户名：\(session.username)").font(.caption).textSelection(.enabled)
            Button(showPassword ? "隐藏密码" : "显示密码") { showPassword.toggle() }
                .controlSize(.small)
            if showPassword {
                Text(verbatim: session.password)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .accessibilityLabel("局域网代理密码：\(session.password)")
            }
            Text("仅同一 IPv4 子网可用。局域网代理连接本身未加密，请只在可信网络使用。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct SingBoxEditor: View {
    let item: SingBoxView.Editor
    let save: (String, String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var configuration = ""
    @ViewState private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.profile == nil ? "粘贴 sing-box 配置" : "重命名配置").font(.headline)
            TextField("配置名称", text: $name)
            if item.profile == nil {
                Text("完整 JSON").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $configuration)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .accessibilityLabel("sing-box JSON 配置")
                    .frame(minHeight: 190)
                    .border(.quaternary)
                Text("仅导入受信任的配置。配置原文保存到钥匙串。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(.callout).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(name, configuration); dismiss() }
                    catch { message = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (item.profile == nil && configuration.isEmpty))
            }
        }
        .padding(20)
        .frame(width: item.profile == nil ? 540 : 360)
        .onAppear { name = item.profile?.name ?? "" }
    }
}
