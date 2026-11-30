import SwiftUI
import UntitledPluginSDK

struct SingBoxView: View {
    @ObservedObject var model: SingBoxController
    @ViewState private var editor: Editor?
    @ViewState private var deleting: SingBoxProfile?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            connection
            configurations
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
            Text("仅代理遵循系统设置的应用。不使用 TUN；关闭代理时恢复此前的设置。")
                .font(.caption).foregroundStyle(.secondary)
            if model.recoveryPending && model.phase == .off {
                Button("恢复原系统代理", action: model.restoreInteractively)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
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
                model.report { try model.select(profile.id) }
            } label: {
                Label(profile.name, systemImage: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Menu {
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
