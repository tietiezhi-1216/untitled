import SwiftUI
import UntitledHost
import UntitledPluginSDK

struct XiaomiRemoteDiagram: View {
    @Binding var selection: XiaomiRemoteButton
    let pressed: Set<XiaomiRemoteButton>
    let isTalking: Bool

    var body: some View {
        VStack(spacing: 13) {
            HStack(spacing: 41) {
                key(.power, size: 37, tint: .red)
                key(.voice, size: 37, tint: .cyan)
            }

            ZStack {
                Circle()
                    .fill(.white.opacity(0.055))
                    .overlay { Circle().strokeBorder(.white.opacity(0.13)) }
                key(.up, size: 30).offset(y: -37)
                key(.left, size: 30).offset(x: -37)
                key(.confirm, size: 38)
                key(.right, size: 30).offset(x: 37)
                key(.down, size: 30).offset(y: 37)
            }
            .frame(width: 111, height: 111)

            VStack(spacing: 8) {
                pair(.back, .volumeUp)
                pair(.home, .volumeDown)
                pair(.menu, .tv)
            }
        }
        .padding(.horizontal, 17)
        .padding(.top, 18)
        .padding(.bottom, 32)
        .background {
            RoundedRectangle(cornerRadius: 31)
                .fill(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.095)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { RoundedRectangle(cornerRadius: 31).strokeBorder(.white.opacity(0.16)) }
                .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("小米遥控器按键布局")
    }

    private func pair(_ left: XiaomiRemoteButton, _ right: XiaomiRemoteButton) -> some View {
        HStack(spacing: 22) {
            key(left, size: 35)
            key(right, size: 35)
        }
    }

    private func key(_ button: XiaomiRemoteButton, size: CGFloat, tint: Color = .white) -> some View {
        let active = pressed.contains(button) || (button == .voice && isTalking)
        let selected = selection == button
        return Button {
            selection = button
        } label: {
            Group {
                if button == .confirm {
                    Text("OK").font(.system(size: 10, weight: .semibold, design: .rounded))
                } else {
                    Image(systemName: button.symbol).font(.system(size: 13, weight: .semibold))
                }
            }
            .foregroundStyle(active || selected ? .white : tint)
            .frame(width: size, height: size)
            .background {
                Circle()
                    .fill(active ? Color.teal : selected ? Color.accentColor : .black.opacity(0.24))
                    .overlay { Circle().strokeBorder(.white.opacity(active || selected ? 0.55 : 0.16)) }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(button.title + "键")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(button.title + "键")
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
