import SwiftUI
import UntitledHost
import UntitledPluginSDK

struct XiaomiRemoteBindingEditor: View {
    @ObservedObject var controls: XiaomiRemoteControls
    let selection: XiaomiRemoteButton
    let canEnableMapping: Bool
    let connected: Bool
    let reportError: (Error) -> Void
    @Binding var selectedGesture: XiaomiButtonGesture
    @ViewState private var libraryName = ""

    var body: some View {
        GroupBox("按键配置") {
            VStack(alignment: .leading, spacing: 10) {
                if canEnableMapping {
                    Toggle("启用按键映射", isOn: Binding(
                        get: { controls.preferences.mappingEnabled },
                        set: { enabled in attempt { try controls.setMappingEnabled(enabled) } }
                    ))
                    mappingStatus
                } else {
                    Text("更新无线麦插件包后可以启用按键映射。")
                        .font(.callout).foregroundStyle(.orange)
                }
                Divider()
                Label(selection.title + "键", systemImage: selection.symbol)
                    .font(.headline)
                if selection == .voice {
                    voiceShortcut
                } else {
                    gesture
                }
                if let last = controls.lastAction { Text("最近动作 · " + last).font(.caption).foregroundStyle(.secondary) }
                if let issue = controls.configurationIssue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }

    }

    @ViewBuilder private var mappingStatus: some View {
        if controls.preferences.mappingEnabled {
            switch controls.inputState {
            case .off:
                Text(connected ? "按键映射尚未启动。" : "连接遥控器后启用已保存的映射。")
                    .font(.callout).foregroundStyle(.secondary)
            case .waiting:
                Text("正在等候 macOS 提供遥控器按键接口。")
                    .font(.callout).foregroundStyle(.secondary)
            case .active:
                Label("按键映射已启用", systemImage: "checkmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            case .shared:
                Label("按键映射已启用 · 共享读取这只遥控器", systemImage: "checkmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            case .unavailable(let message):
                Text(message).font(.callout).foregroundStyle(.orange)
                Button("重试按键映射") { attempt { try controls.setMappingEnabled(true) } }
            }
        } else {
            Text("使用自定义映射需要输入监控和辅助功能权限。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var gesture: some View {
        let binding = Binding<XiaomiButtonBinding>(get: {
            controls.preferences.mappings(for: selection, profile: controls.preferences.selectedProfile)[selectedGesture]
        }, set: { value in attempt { try controls.setBinding(value, button: selection, gesture: selectedGesture) } })
        return VStack(alignment: .leading, spacing: 8) {
            Picker("触发方式", selection: $selectedGesture) {
                ForEach(XiaomiButtonGesture.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            XiaomiActionEditor(binding: binding, allowsSequence: true)
            if selectedGesture != .doubleTap {
                Picker("持续按住时", selection: Binding(get: { controls.preferences.mappings(for: selection, profile: controls.preferences.selectedProfile).heldMode ?? .automatic }, set: { mode in attempt { try controls.setHoldMode(mode, for: selection) } })) {
                    ForEach(XiaomiHoldMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            if binding.wrappedValue.action == .sequence { XiaomiSequenceEditor(binding: binding) }
            if let library = controls.preferences.library, !library.isEmpty {
                Menu("从动作库选取") {
                    ForEach(library) { entry in Button(entry.name) { binding.wrappedValue = entry.binding } }
                }
            }
            HStack {
                TextField("收藏动作名称", text: $libraryName)
                Button("存入动作库") {
                    let entry = XiaomiNamedAction(name: String(libraryName.prefix(80)), binding: binding.wrappedValue)
                    attempt { try controls.change { $0.library = ($0.library ?? []) + [entry] }; libraryName = "" }
                }.disabled(libraryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !binding.wrappedValue.isConfigured)
            }
        }
    }

    private var voiceShortcut: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("同步触发", selection: Binding(
                get: { controls.preferences.voiceShortcut },
                set: { shortcut in attempt { try controls.setVoiceShortcut(shortcut) } }
            )) {
                ForEach(XiaomiVoiceShortcut.allCases) { Text($0.title).tag($0) }
            }
            .disabled(!canEnableMapping)
            Toggle("监听实体语音键并主动开麦", isOn: .init(get: { controls.preferences.voiceKeyMonitoring == true },
                    set: { enabled in attempt { try controls.setVoiceKeyMonitoring(enabled) } }))
            if controls.preferences.voiceKeyMonitoring == true && !controls.preferences.mappingEnabled {
                switch controls.inputState {
                case .active: Label("正在监听实体语音键", systemImage: "checkmark.circle").font(.caption)
                case .unavailable(let message): Text(message).font(.caption).foregroundStyle(.orange)
                default: Text("正在等待遥控器按键接口").font(.caption)
                }
            }
            Text("在听写应用中选择同一个回环麦克风和触发键。实体键监听需要输入监控。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { reportError(error) }
    }
}
