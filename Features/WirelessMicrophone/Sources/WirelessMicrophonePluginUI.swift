import AppKit
import Combine
import SwiftUI
import UntitledCore

package struct WirelessMicrophoneFeatureView: View {
    let feature: WirelessMicrophoneFeature
    @EnvironmentObject private var store: AppStore

    package init(feature: WirelessMicrophoneFeature) { self.feature = feature }

    package var body: some View {
        let controller = feature.controller(in: store)
        WirelessMicrophoneView(
            controller: controller,
            controls: controller.controls,
            localInput: controller.localInput,
            defaultCommands: feature.defaultCommands,
            isEnabled: store.isEnabled(.wirelessMic),
            needsUpgrade: false,
            canEnableMapping: true
        ) {
            store.handleExecutionError($0)
        }
    }
}

private struct WirelessMicrophoneView: View {
    @ObservedObject var controller: WirelessMicrophoneController
    @ObservedObject var controls: XiaomiRemoteControls
    @ObservedObject var localInput: WirelessMicrophoneLocalInput
    let defaultCommands: [AppCommand]
    let isEnabled: Bool
    let needsUpgrade: Bool
    let canEnableMapping: Bool
    let reportError: (Error) -> Void
    @ViewState private var copiedInstallCommand = false
    @ViewState private var selectedButton = XiaomiRemoteButton.voice
    @ViewState private var gesture = XiaomiButtonGesture.tap
    @ViewState private var page = Page.mapping
    @ViewState private var setupStatus: String?
    @ViewState private var inputSources: [XiaomiVoiceInputSource.Choice] = []
    enum Page: String, CaseIterable {
        case mapping = "按键映射", connection = "连接与语音", profiles = "方案与动作", applications = "聚焦与翻页", stats = "使用统计", history = "回眸", shortcuts = "快捷键"
    }

    var body: some View {
        Group {
            if needsUpgrade {
                Label("通过「插件商店 → 从 ZIP 安装」更新无线麦，启用小米遥控器连接。", systemImage: "arrow.down.circle")
            } else {
                FeaturePageScaffold {
                    FeaturePageHeader(
                        title: FeatureID.wirelessMic.title,
                        summary: FeatureID.wirelessMic.subtitle,
                        selection: $page
                    )
                } content: {
                    FeatureTabContent(page: page) { activePage in
                        ScrollViewReader { scrolling in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 14) {
                                    switch activePage {
                                    case .mapping:
                                        connection(showRemembered: false)
                                        GroupBox("小米蓝牙遥控器 2 Pro · RC003") {
                                            XiaomiRemoteMappingGrid(controls: controls, selection: .init(get: { selectedButton }, set: { value in
                                                selectedButton = value
                                                withAnimation { scrolling.scrollTo("editor", anchor: .top) }
                                            }), gesture: $gesture, isTalking: controller.isTalking)
                                            .padding(6)
                                        }
                                        XiaomiRemoteBindingEditor(controls: controls, selection: selectedButton, canEnableMapping: canEnableMapping,
                                                                  connected: connected, reportError: reportError, selectedGesture: $gesture).id("editor")
                                        if let last = controls.pressed.first { Text("实体按键 · " + last.title) }
                                    case .connection:
                                        connection(showRemembered: true)
                                        voice
                                        audioOptions
                                    case .profiles: XiaomiProfilesView(controls: controls, report: reportError)
                                    case .applications: XiaomiApplicationRulesView(controls: controls, report: reportError)
                                    case .stats: XiaomiUsageView(journal: controller.journal)
                                    case .history: XiaomiHistoryView(journal: controller.journal, clients: controller.agentAccess, recordings: controller.recordings, controls: controls, report: reportError)
                                    case .shortcuts:
                                        FeatureShortcutsCard(
                                            feature: .wirelessMic,
                                            title: "无线麦快捷键",
                                            defaultCommands: defaultCommands,
                                            footer: "可绑定查找/断开小米遥控器，以及按住快捷键临时使用 Mac 实体麦克风收音。"
                                        )
                                    }
                                }
                                .padding(.horizontal, PanelLayout.contentInset)
                                .padding(.bottom, 16)
                            }
                            .scrollContentBackground(.hidden)
                            .onChange(of: gesture) { _, _ in if activePage == .mapping { scrolling.scrollTo("editor", anchor: .top) } }
                        }
                    }
                }
            }
        }.disabled(!isEnabled)
        .onAppear { if !needsUpgrade { controller.refreshAudioDevice(); inputSources = XiaomiVoiceInputSource.choices() } }
        .panelRegion("wirelessMicrophone.dashboard")
    }

    private func connection(showRemembered: Bool) -> some View {
        GroupBox("小米遥控器") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(connectionStatus, systemImage: connected ? "link.circle.fill" : "dot.radiowaves.left.and.right")
                        .lineLimit(1)
                    if let percent = controller.battery, connected {
                        Label("\(percent)%", systemImage: "battery.75").font(.caption)
                    }
                    Spacer()
                    connectionControls
                }
                if case .systemPairing(let name) = controller.connection {
                    Text("在打开的蓝牙设置里连接 \(name)。配对完成后，无线麦会继续接通语音。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !connected {
                    Text("首次连接时，同时长按遥控器的主页键和菜单键，再选择列表中的 MI RC。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if showRemembered {
                    if !connected, controller.connection == .idle || controller.connection == .choosing {
                        ForEach(controls.preferences.rememberedDevices ?? []) { saved in
                            HStack {
                                Label(saved.name, systemImage: "clock.arrow.circlepath").lineLimit(1)
                                Spacer()
                                Button("重新连接") { attempt { try controller.reconnect(saved) } }
                                Button("移除记录") { attempt { try controls.change { $0.rememberedDevices?.removeAll { $0.id == saved.id } } } }
                            }
                        }
                    }
                    Toggle("意外断开后重新查找这只遥控器", isOn: .init(get: { controls.preferences.reconnectAfterLoss == true },
                           set: { value in attempt { try controls.change { $0.reconnectAfterLoss = value } } }))
                }
                if let code = controller.pairingCode {
                    pairingPrompt(code)
                }
                if let issue = controller.issue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                }
                if controller.connection == .idle, controller.systemPairingRemote != nil {
                    Button("在 macOS 蓝牙中配对") { attempt { try controller.pairInSystem() } }
                }
                if controller.connection == .discovering || controller.connection == .choosing {
                    ForEach(controller.devices) { device in
                        HStack {
                            Label(device.name, systemImage: "av.remote").lineLimit(1)
                            if device.needsPairing {
                                Text("首次配对").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("连接") { attempt { try controller.connect(device.id) } }
                                .accessibilityLabel("连接 \(device.name)")
                        }
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder private var connectionControls: some View {
        switch controller.connection {
        case .idle, .choosing:
            Button("查找遥控器") { attempt { try controller.discover() } }
                .buttonStyle(.borderedProminent)
            if controller.isRunning { Button("关闭") { controller.stop() } }
        case .discovering:
            Button("停止查找") { controller.stop() }
        case .pairing, .systemPairing, .connecting:
            Button("取消连接") { controller.stop() }
        case .connected:
            Button("断开") { controller.stop() }
        }
    }

    @ViewBuilder private func pairingPrompt(_ code: XiaomiRemotePairingCode) -> some View {
        switch code {
        case .compare:
            VStack(alignment: .leading, spacing: 8) {
                Text("请核对配对码 \(code.digits)。")
                HStack {
                    Button("配对码一致") { attempt { try controller.confirmPairingCode(true) } }
                    Button("取消配对") { attempt { try controller.confirmPairingCode(false) } }
                }
            }
        case .enterOnRemote:
            Text("请在遥控器上输入配对码 \(code.digits)。")
        }
    }

    private var audioOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("回环音频输出") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("发送到", selection: .init(get: { controls.preferences.outputUID ?? (controller.routes.first { $0.name == controller.inputName }?.id ?? SharingAudioDevices.inputUID) },
                                                       set: { uid in attempt { try controller.setRoute(uid) } })) {
                        Text("仅在插件内试音").tag("")
                        if !controller.routes.contains(where: { $0.id == SharingAudioDevices.inputUID }) {
                            Text("Untitled Microphone（未安装）").tag(SharingAudioDevices.inputUID)
                        }
                        if let saved = controls.preferences.outputUID, !saved.isEmpty, saved != SharingAudioDevices.inputUID,
                           !controller.routes.contains(where: { $0.id == saved }) { Text("上次选择的设备已离线").tag(saved) }
                        ForEach(controller.routes) { device in Text(device.name).tag(device.id) }
                    }.disabled(controller.voiceStatus != .idle || localInput.mode != .idle)
                    HStack {
                        Text("输出增益")
                        Slider(value: .init(get: { controls.preferences.gain ?? 1 }, set: { value in attempt { try controller.setGain(value) } }), in: 0...2, step: 0.05)
                        Text("\(Int(((controls.preferences.gain ?? 1) * 100).rounded()))%").monospacedDigit()
                    }
                    HStack {
                        Button(localInput.mode == .tone ? "停止测试音" : "发送 1 秒测试音") {
                            if localInput.mode == .tone { localInput.stop() } else { attempt { try controller.startTone() } }
                        }.disabled(controller.inputName == nil || controller.isTalking || localInput.mode == .microphone)
                        Button("刷新音频设备") { controller.refreshAudioDevice() }
                    }
                    if let status = localInput.status { Text(status).font(.callout).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("本次语音诊断") {
                let result = controller.voiceReport
                VStack(alignment: .leading, spacing: 5) {
                    Text("实体键或遥控器开麦通知　" + (result.keyObserved ? "已收到" : "待按键"))
                    Text("音频流　" + (result.streamStarted ? "已开启" : "待开启"))
                    Text("最近结束的语音　\(result.packets) 包 · \(result.samples) 个采样 · 峰值 \(Int(result.peak * 100))%").monospacedDigit()
                    Button("复制诊断摘要") {
                        let value = ["Untitled 无线麦", "连接 · " + (connected ? "已连接" : "未连接"),
                                     "输入监控 · " + (controls.authorized(.inputMonitoring) ? "已授权" : "未授权"),
                                     "辅助功能 · " + (controls.authorized(.accessibility) ? "已授权" : "未授权"),
                                     "回环输入 · " + (controller.inputName == nil ? "未就绪" : "已就绪"),
                                     "开麦请求 \(result.requestedOpen)，音频包 \(result.packets)，采样 \(result.samples)"].joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("语音工具") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("语音键", selection: .init(get: { controls.preferences.voiceShortcut }, set: { value in attempt { try controls.setVoiceShortcut(value) } })) {
                        ForEach(XiaomiVoiceShortcut.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("听写期间的输入法", selection: .init(get: { controls.preferences.voiceInputSource ?? "" },
                            set: { value in attempt { try controls.change { $0.voiceInputSource = value.isEmpty ? nil : value } } })) {
                        Text("沿用当前输入法").tag("")
                        ForEach(inputSources) { Text($0.name).tag($0.id) }
                    }
                    Toggle("监听实体语音键并主动请求开麦", isOn: .init(get: { controls.preferences.voiceKeyMonitoring == true },
                           set: { value in attempt { try controls.setVoiceKeyMonitoring(value) } }))
                    HStack {
                        Menu("快速设置听写工具") {
                            Button("豆包／微信输入法 · 按住 Fn") { attempt { try controls.configurePushToTalk(.function); setupStatus = "已配置按住 Fn。" } }
                            Button("Typeless · 点按 Fn") { attempt { try controls.configurePushToTalk(.functionTap); setupStatus = "已配置点按 Fn。" } }
                            Button("仅作麦克风") { attempt { try controls.setVoiceShortcut(.none); setupStatus = "已配置仅收音。" } }
                        }
                        Button("应用本机配置助手的设置") { attempt { try applySetup() } }
                    }
                    if let setupStatus { Text(setupStatus).font(.caption).foregroundStyle(.secondary) }
                    Toggle("允许实验性手动开麦", isOn: .init(get: { controls.preferences.experimentalOpen == true },
                        set: { value in attempt {
                            if !value && controller.manualSession { try controller.toggleRemoteSession() }
                            try controls.change { $0.experimentalOpen = value }
                        } }))
                    if controls.preferences.experimentalOpen == true {
                        Button(controller.manualSession ? "结束遥控器开麦" : "手动请求遥控器开麦") { attempt { try controller.toggleRemoteSession() } }
                            .disabled(!connected)
                        Text("遥控器固件可以拒绝或提前结束此请求。").font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("Mac 备用麦克风") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("实体输入", selection: .init(get: { controls.preferences.microphoneUID ?? "" },
                                                       set: { uid in attempt { try controls.change { $0.microphoneUID = uid } } })) {
                        Text("系统默认实体麦克风").tag("")
                        ForEach(controller.hardwareInputs) { device in Text(device.name).tag(device.id) }
                    }.disabled(localInput.mode != .idle)
                    Button(localInput.mode == .microphone ? "结束 Mac 收音" : "开始 Mac 收音") {
                        if localInput.mode == .microphone { controller.stopLocalMic() } else { attempt { try controller.startLocalMic() } }
                    }.disabled(controller.isTalking || localInput.mode == .tone)
                    if localInput.mode == .microphone { ProgressView(value: localInput.level).accessibilityLabel("Mac 麦克风电平") }
                    Text("可在本插件的快捷键面板设置「按住使用 Mac 麦克风」。").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
        }
    }

    private func applySetup() throws {
        struct Staged: Decodable { let version: Int; let trigger: XiaomiVoiceShortcut }
        guard let file = controller.journal.directory?.appendingPathComponent("setup.json"), FileManager.default.fileExists(atPath: file.path) else {
            setupStatus = "当前没有待应用的设置。"
            return
        }
        guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 4096 else { throw PluginError.invalid("待应用的设置无效。") }
        let staged = try JSONDecoder().decode(Staged.self, from: Data(contentsOf: file))
        guard staged.version == 1 else { throw PluginError.invalid("待应用的设置版本不受支持。") }
        try controls.setVoiceShortcut(staged.trigger)
        try FileManager.default.removeItem(at: file)
        setupStatus = "已应用语音键设置 · " + staged.trigger.title
    }

    private var voiceStatus: String {
        guard connected else { return "连接遥控器后可试音" }
        switch controller.voiceStatus {
        case .opening: return "已收到语音键，正在等待音频"
        case .receiving: return "正在接收遥控器语音"
        case .idle:
            return controller.didReceiveVoice ? "已收到遥控器语音" : "按住遥控器的语音键试音，松开结束"
        }
    }

    private var voice: some View {
        GroupBox("按住说话") {
            VStack(alignment: .leading, spacing: 10) {
                Label(voiceStatus, systemImage: controller.isTalking ? "mic.fill" : "mic")
                    .foregroundStyle(controller.isTalking ? Color.accentColor : .secondary)
                ProgressView(value: controller.level)
                    .accessibilityLabel("遥控器输入电平")
                if let name = controller.inputName {
                    Text("在录音、会议或听写软件中选择 \(name) 作为麦克风。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !controller.routes.isEmpty {
                    Text("要把语音送入其他应用，请在下方选择可用的回环音频输出。").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("电平可直接试音。要给其他应用传送语音，请安装 Untitled Microphone。")
                        .font(.callout).foregroundStyle(.secondary)
                    if let setup = Bundle.main.url(forResource: "InstallMicrophone", withExtension: "command", subdirectory: "WirelessMicrophone") {
                        Button("安装虚拟麦克风…") {
                            if !NSWorkspace.shared.open(setup) { reportError(PluginError.invalid("无法打开安装窗口，可以使用下方的终端命令。")) }
                        }
                    }
                    if let installer = Bundle.main.url(forResource: "install", withExtension: "sh", subdirectory: "PeripheralAudio") {
                        Button(copiedInstallCommand ? "已复制安装命令" : "复制安装命令") {
                            let path = installer.path.replacingOccurrences(of: "'", with: "'\\''")
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("sudo '\(path)' install", forType: .string)
                            copiedInstallCommand = true
                        }
                        Text("在终端执行后重启 Mac。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("刷新输入设备") { controller.refreshAudioDevice() }
                    .controlSize(.small)
                if let outputIssue = controller.outputIssue {
                    Text(outputIssue).font(.callout).foregroundStyle(.orange)
                }
            }
            .padding(.top, 4)
        }
    }

    private var connected: Bool {
        if case .connected = controller.connection { return true }
        return false
    }

    private var connectionStatus: String {
        switch controller.connection {
        case .idle: "未连接"
        case .discovering: "正在查找遥控器"
        case .choosing: controller.devices.isEmpty ? "未找到附近的小米遥控器" : "请选择遥控器"
        case .pairing(let name): "正在配对 \(name)"
        case .systemPairing(let name): "等待 macOS 配对 \(name)"
        case .connecting(let name): "\(controller.connectionProgress.title) · \(name)"
        case .connected(let name): "已连接 \(name)"
        }
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { reportError(error) }
    }
}
