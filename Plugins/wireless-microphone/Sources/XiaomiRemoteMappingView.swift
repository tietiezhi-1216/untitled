import SwiftUI
import UntitledHost
import UntitledPluginSDK

struct XiaomiRemoteKeyPicker: View {
    @Binding var selection: XiaomiRemoteButton
    let pressed: Set<XiaomiRemoteButton>
    let isTalking: Bool

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible())], spacing: 6) {
            ForEach(XiaomiRemoteButton.allCases) { button in
                key(button)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("小米遥控器按键")
    }

    private func key(_ button: XiaomiRemoteButton) -> some View {
        let active = pressed.contains(button) || (button == .voice && isTalking)
        let selected = selection == button
        return Button {
            selection = button
        } label: {
            Label(button.title, systemImage: button.symbol)
                .fontWeight(selected ? .semibold : .regular)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .tint(active ? .teal : selected ? .accentColor : nil)
        .accessibilityLabel(button.title + "键")
        .accessibilityValue(active ? "已按下" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct XiaomiRemoteBindingEditor: View {
    @ObservedObject var controls: XiaomiRemoteControls
    let selection: XiaomiRemoteButton
    let canEnableMapping: Bool
    let connected: Bool
    let reportError: (Error) -> Void
    @State private var selectedGesture = XiaomiButtonGesture.tap
    @State private var shortcutError: String?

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
                if let issue = controls.configurationIssue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
        .onChange(of: selection) { _, _ in
            selectedGesture = .tap
            shortcutError = nil
        }
        .onChange(of: selectedGesture) { _, _ in shortcutError = nil }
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
        let binding = controls.preferences[selection][selectedGesture]
        return VStack(alignment: .leading, spacing: 8) {
            Picker("触发方式", selection: $selectedGesture) {
                ForEach(XiaomiButtonGesture.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)

            Picker("动作", selection: Binding(
                get: { binding.action },
                set: { action in
                    attempt { try controls.setBinding(.init(action: action, shortcut: binding.shortcut),
                                                      button: selection, gesture: selectedGesture) }
                }
            )) {
                ForEach(XiaomiButtonAction.allCases) { Text($0.title).tag($0) }
            }

            if binding.action == .shortcut {
                ShortcutRecorder(hotKey: Binding(
                    get: { binding.shortcut },
                    set: { shortcut in
                        attempt { try controls.setBinding(.init(action: .shortcut, shortcut: shortcut),
                                                          button: selection, gesture: selectedGesture) }
                    }
                ), error: $shortcutError, allowedInputs: ShortcutInputKind.keyboard)
                .fixedSize()
            }
            if let shortcutError { Text(shortcutError).font(.callout).foregroundStyle(.orange) }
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
            Text("按住实体语音键收音。要同步触发听写，请在听写应用中选择 Untitled Microphone 和相同按键。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { reportError(error) }
    }
}
