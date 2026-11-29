import Foundation
import UntitledHost
import UntitledPluginSDK

extension ActionKind {
    static let holdWirelessLocalMic = Self(rawValue: "holdWirelessLocalMic")
    static let shareWirelessMicrophone = Self(rawValue: "shareWirelessMicrophone")
}

@MainActor package final class WirelessMicrophonePluginRuntime: NativePluginRuntime {
    package let actions: Set<ActionKind> = [.shareWirelessMicrophone, .holdWirelessLocalMic]
    package var actionPresentation: [ActionKind: PluginActionPresentation] {
        [.shareWirelessMicrophone: .init(title: "查找或断开小米遥控器", symbol: "mic",
          detail: "查找或断开小米遥控器", bindingHelp: "在无线麦中查找小米蓝牙遥控器，或断开现有连接。",
          minimumHostVersion: "0.13.51"),
         .holdWirelessLocalMic: .init(title: "按住使用 Mac 麦克风", symbol: "mic", detail: "无线麦的备用实体麦克风",
                                       bindingHelp: "按住快捷键收音，松开结束。", minimumHostVersion: "0.14.0")]
    }

    private let factory: () -> WirelessMicrophoneController
    private var controllers: [String: WirelessMicrophoneController] = [:]

    package init(factory: (() -> WirelessMicrophoneController)? = nil) {
        self.factory = factory ?? { WirelessMicrophoneController() }
    }

    package func registerUI(in registry: PluginUIRegistry) {
        registry.register(WirelessMicrophonePluginUIProvider(runtime: self))
    }

    func controller(for pluginID: String, in host: PluginStore) -> WirelessMicrophoneController {
        if let controller = controllers[pluginID] { return controller }
        let controller = factory()
        controller.isAllowed = { [weak host] in host?.enabledPlugin(pluginID, allowing: .shareWirelessMicrophone) != nil }
        controller.requireBluetooth = { [weak host] in
            guard let host else { throw PluginError.invalid("宿主已关闭。") }
            try host.permissionClient(for: pluginID).require([.bluetooth])
        }
        controller.controls.configure(
            destination: host.pluginPreferencesDirectory.appendingPathComponent(pluginID + ".remote-controls.json"),
            permissions: host.permissionClient(for: pluginID)
        )
        let directory = host.pluginPreferencesDirectory.appendingPathComponent(pluginID + ".wireless", isDirectory: true)
        controller.journal.configure(directory)
        controller.recordings.configure(directory)
        controller.agentAccess.configure(directory: directory, pluginID: pluginID)
        controllers[pluginID] = controller
        return controller
    }

    func toggle(pluginID: String, in host: PluginStore) throws {
        guard host.enabledPlugin(pluginID, allowing: .shareWirelessMicrophone) != nil else {
            throw PluginError.invalid("请先安装并启用无线麦。")
        }
        let controller = controller(for: pluginID, in: host)
        if controller.isRunning { controller.stop() }
        else { try controller.discover() }
    }

    package func perform(_ command: PluginCommand, for pluginID: String, in host: PluginStore) async throws {
        if command.action == .holdWirelessLocalMic {
            let controller = controller(for: pluginID, in: host)
            if controller.localInput.mode == .microphone { controller.stopLocalMic() } else { try controller.startLocalMic() }
        } else { try toggle(pluginID: pluginID, in: host) }
    }

    package func shortcutGesture(for command: PluginCommand, pluginID: String, channel: PluginShortcutChannel,
                                 in host: PluginStore) -> PluginShortcutGesture? {
        guard command.action == .holdWirelessLocalMic else { return nil }
        let stop = { [weak self] in self?.controllers[pluginID]?.stopLocalMic(owner: command.id); return }
        return .init(press: { [weak self, weak host] in
            guard let self, let host, host.enabledPlugin(pluginID, allowing: .holdWirelessLocalMic) != nil else { return }
            try self.controller(for: pluginID, in: host).startLocalMic(owner: command.id)
        }, release: stop, cancel: stop)
    }

    package func didReplace(_ previous: InstalledPlugin, with plugin: InstalledPlugin, in host: PluginStore) {
        if plugin.manifest.actions.contains(.shareWirelessMicrophone) { controllers[plugin.id]?.stop() }
        else { controllers.removeValue(forKey: plugin.id)?.stop() }
    }

    package func didSetEnabled(_ plugin: InstalledPlugin, in host: PluginStore) {
        if !plugin.isEnabled { controllers[plugin.id]?.stop() }
    }

    package func willUninstall(_ plugin: InstalledPlugin, in host: PluginStore) throws {
        let instance = controller(for: plugin.id, in: host)
        try instance.agentAccess.revokeAll()
        controllers.removeValue(forKey: plugin.id)?.stop()
    }

    package func prepareForQuit() async -> Bool {
        for controller in controllers.values { controller.stop() }
        return true
    }
}
