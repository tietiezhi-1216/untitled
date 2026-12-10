import Foundation
import UntitledCore

extension ActionKind {
    package static let holdWirelessLocalMic = Self(rawValue: "holdWirelessLocalMic")
    package static let shareWirelessMicrophone = Self(rawValue: "shareWirelessMicrophone")
}

@MainActor package final class WirelessMicrophoneFeature: FeatureModule {
    package let featureID: FeatureID = .wirelessMic
    package let actions: Set<ActionKind> = [.shareWirelessMicrophone, .holdWirelessLocalMic]
    package var actionPresentation: [ActionKind: ActionPresentation] {
        [
            .shareWirelessMicrophone: .init(
                title: "查找或断开小米遥控器", symbol: "mic",
                detail: "查找或断开小米遥控器",
                bindingHelp: "在无线麦中查找小米蓝牙遥控器，或断开现有连接。"
            ),
            .holdWirelessLocalMic: .init(
                title: "按住使用 Mac 麦克风", symbol: "mic",
                detail: "无线麦的备用实体麦克风",
                bindingHelp: "按住快捷键收音，松开结束。"
            ),
        ]
    }
    package var defaultCommands: [AppCommand] {
        [
            AppCommand(featureID: .wirelessMic, templateID: "wirelessMic.toggle", title: "查找或断开小米遥控器",
                       action: .shareWirelessMicrophone),
            AppCommand(featureID: .wirelessMic, templateID: "wirelessMic.holdLocal", title: "按住使用 Mac 麦克风",
                       action: .holdWirelessLocalMic),
        ]
    }

    private let factory: () -> WirelessMicrophoneController
    private var _controller: WirelessMicrophoneController?

    package var isRunning: Bool { _controller?.isRunning == true }
    package var statusSummary: String {
        guard let controller = _controller else { return "关闭" }
        return controller.isRunning ? "已连接" : "关闭"
    }

    package init(factory: (() -> WirelessMicrophoneController)? = nil) {
        self.factory = factory ?? { WirelessMicrophoneController() }
    }

    func controller(in host: AppStore) -> WirelessMicrophoneController {
        if let existing = _controller { return existing }
        let controller = factory()
        controller.isAllowed = { [weak host] in host?.isEnabled(.wirelessMic) == true }
        controller.requireBluetooth = { [weak host] in
            guard let host else { throw PluginError.invalid("应用已关闭。") }
            try host.permissionClient(for: .wirelessMic).require([.bluetooth])
        }
        controller.controls.configure(
            destination: host.preferencesDirectory.appendingPathComponent(featureID.rawValue + ".remote-controls.json"),
            permissions: host.permissionClient(for: .wirelessMic)
        )
        let directory = host.preferencesDirectory.appendingPathComponent(featureID.rawValue + ".wireless", isDirectory: true)
        controller.journal.configure(directory)
        controller.recordings.configure(directory)
        controller.agentAccess.configure(directory: directory, pluginID: featureID.rawValue)
        _controller = controller
        return controller
    }

    package func toggle(in host: AppStore) throws {
        guard host.isEnabled(.wirelessMic) else {
            throw PluginError.invalid("请先启用无线麦。")
        }
        let controller = controller(in: host)
        if controller.isRunning { controller.stop() }
        else { try controller.discover() }
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        if command.action == .holdWirelessLocalMic {
            let controller = controller(in: host)
            if controller.localInput.mode == .microphone { controller.stopLocalMic() }
            else { try controller.startLocalMic() }
        } else {
            try toggle(in: host)
        }
    }

    package func shortcutGesture(for command: AppCommand, channel: FeatureShortcutChannel, in host: AppStore) -> FeatureShortcutGesture? {
        guard command.action == .holdWirelessLocalMic else { return nil }
        let stop = { [weak self] in self?._controller?.stopLocalMic(owner: command.id); return }
        return .init(
            press: { [weak self, weak host] in
                guard let self, let host, host.isEnabled(.wirelessMic) else { return }
                try self.controller(in: host).startLocalMic(owner: command.id)
            },
            release: stop,
            cancel: stop
        )
    }

    package func didSetEnabled(_ enabled: Bool, in host: AppStore) {
        if !enabled { _controller?.stop() }
    }

    package func prepareForQuit() async -> Bool {
        _controller?.stop()
        return true
    }
}
