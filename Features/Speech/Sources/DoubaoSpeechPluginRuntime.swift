import Carbon
import Foundation
import UntitledCore

extension ActionKind {
    package static let toggleDoubaoDictation = Self(rawValue: "toggleDoubaoDictation")
    package static let holdDoubaoDictation = Self(rawValue: "holdDoubaoDictation")
    package static let cancelDoubaoDictation = Self(rawValue: "cancelDoubaoDictation")
}

@MainActor package final class SpeechFeature: FeatureModule {
    nonisolated static let presentation: [ActionKind: ActionPresentation] = [
        .toggleDoubaoDictation: .init(title: "开始或结束听写", symbol: "mic", detail: "语音输入"),
        .holdDoubaoDictation: .init(title: "按住说话", symbol: "mic.fill", detail: "按住说话，松开结束",
                                    bindingHelp: "按住开始听写，松开结束。"),
        .cancelDoubaoDictation: .init(title: "取消听写", symbol: "xmark.circle", detail: "语音输入"),
    ]

    package let featureID: FeatureID = .speech
    package let actions = Set(SpeechFeature.presentation.keys)
    package var actionPresentation: [ActionKind: ActionPresentation] { Self.presentation }
    package var defaultCommands: [AppCommand] {
        [
            AppCommand(featureID: .speech, templateID: "speech.hold", title: "按住说话",
                       action: .holdDoubaoDictation, hotKey: .rightCommand),
            AppCommand(featureID: .speech, templateID: "speech.toggle", title: "开始或结束听写",
                       action: .toggleDoubaoDictation),
        ]
    }

    private var _controller: DoubaoDictationController?
    private let factory: (URL) -> DoubaoDictationController

    package var isBusy: Bool { _controller?.isBusy == true }
    package var statusSummary: String {
        guard let controller = _controller else { return "就绪" }
        return controller.isBusy ? controller.statusTitle : "就绪"
    }

    package init(factory: ((URL) -> DoubaoDictationController)? = nil) {
        self.factory = factory ?? { DoubaoDictationController(preferencesURL: $0) }
    }

    private func preferencesURL(in host: AppStore) -> URL {
        host.preferencesDirectory.appendingPathComponent(featureID.rawValue + ".dictation.json")
    }

    func controller(in host: AppStore) -> DoubaoDictationController {
        if let existing = _controller { return existing }
        let controller = factory(preferencesURL(in: host))
        controller.isAllowed = { [weak host] in host?.isEnabled(.speech) == true }
        controller.hudStyle = { .defaults }
        controller.requirePermissions = { [weak host] ids in
            guard let host else { throw PluginError.invalid("应用已关闭。") }
            try host.permissionClient(for: .speech).require(ids)
        }
        controller.hasInsertionAccess = { [weak host] in
            host?.permissionClient(for: .speech).isAuthorized(.accessibility) == true
        }
        controller.registerEscape = { [weak self, weak host] gesture, cancel in
            guard let self, let host else { return nil }
            return self.registerEscape(gesture: gesture, in: host, cancel: cancel)
        }
        _controller = controller
        controller.syncWeChatStandby()
        return controller
    }

    private func registerEscape(gesture: DictationGesture, in host: AppStore, cancel: @escaping () -> Void) -> (() -> Void)? {
        let escape = HotKey(keyCode: UInt32(kVK_Escape), modifiers: 0, key: "⎋")
        guard !host.runtime.reservesShortcut(escape), host.isEnabled(.speech) else { return nil }
        var modifiers: [UInt32] = [0]
        if case .hold(let commandID) = gesture,
           let key = host.commands(for: .speech).first(where: { $0.id == commandID && $0.isEnabled })?.hotKey {
            let mask = key.isRightCommand ? UInt32(cmdKey) : key.isRightControl ? UInt32(controlKey) : key.modifiers
            if mask != 0, mask != UInt32(cmdKey | optionKey) { modifiers.append(mask) }
        }
        let stops = modifiers.compactMap { modifier in
            host.registerTemporaryShortcut(
                HotKey(keyCode: UInt32(kVK_Escape), modifiers: modifier, key: "⎋"),
                feature: .speech,
                action: .cancelDoubaoDictation,
                onPress: cancel
            )
        }
        guard !stops.isEmpty else { return nil }
        return { stops.forEach { $0() } }
    }

    package func receive(_ event: FeatureRuntimeEvent, in host: AppStore) {
        switch event {
        case .didLaunch:
            syncStandbyIfNeeded(in: host)
        case .didReloadShortcuts, .shortcutPolicyChanged:
            _controller?.refreshEscapeShortcut()
        default: break
        }
    }

    package func didSetEnabled(_ enabled: Bool, in host: AppStore) {
        if enabled {
            syncStandbyIfNeeded(in: host)
        } else {
            _controller?.cancel(message: "语音听写已停用。")
            _controller?.teardownWeChatStandby()
            WeChatASRStandbyCoordinator.shared.teardown(clearCredentials: true)
            WeChatASRSessionCache.shared.clear()
            DoubaoIMETokenStore.shared.clear()
        }
    }

    package func prepareForQuit() async -> Bool {
        _controller?.cancel(message: "应用正在退出，听写已停止。")
        _controller?.teardownWeChatStandby()
        await WeChatASRStandbyCoordinator.shared.teardownAndWait(clearCredentials: true)
        WeChatASRSessionCache.shared.clear()
        DoubaoIMETokenStore.shared.clear()
        if let history = _controller?.history {
            await history.finishPendingIO()
        }
        return true
    }

    private func syncStandbyIfNeeded(in host: AppStore) {
        guard host.isEnabled(.speech) else { return }
        if let existing = _controller {
            existing.syncWeChatStandby()
        } else if DictationPreferences.loadsWeChatFastWake(at: preferencesURL(in: host)) {
            _ = controller(in: host)
        }
    }

    package func shortcutGesture(for command: AppCommand, channel: FeatureShortcutChannel, in host: AppStore) -> FeatureShortcutGesture? {
        guard command.action == .holdDoubaoDictation else { return nil }
        return .init(
            press: { [weak self, weak host] in
                guard let self, let host else { return }
                try self.perform(command.action, holdCommandID: command.id, in: host)
            },
            release: { [weak self] in self?._controller?.holdReleased(command.id) },
            cancel: channel == .modifier ? { [weak self] in self?._controller?.holdCancelled(command.id) } : nil
        )
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        try perform(command.action, in: host)
    }

    package func toggle(in host: AppStore) throws {
        try perform(.toggleDoubaoDictation, in: host)
    }

    package func cancel() {
        _controller?.cancel()
    }

    package func perform(_ action: ActionKind, holdCommandID: UUID? = nil, in host: AppStore) throws {
        guard host.isEnabled(.speech) else {
            throw PluginError.invalid("请先启用语音听写。")
        }
        let controller = controller(in: host)
        switch action {
        case .toggleDoubaoDictation: try controller.toggle()
        case .holdDoubaoDictation:
            if let holdCommandID { try controller.holdPressed(holdCommandID) }
            else { try controller.toggle() }
        case .cancelDoubaoDictation: controller.cancel()
        default: throw PluginError.invalid("不支持的语音听写操作。")
        }
    }
}
