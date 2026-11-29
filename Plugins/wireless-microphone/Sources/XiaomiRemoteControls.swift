import AppKit
import Combine
import Foundation
import UntitledPluginSDK

@MainActor final class XiaomiRemoteControls: ObservableObject {
    @Published private(set) var preferences = XiaomiRemotePreferences()
    @Published private(set) var pressed: Set<XiaomiRemoteButton> = []
    @Published private(set) var inputState: XiaomiRemoteInputState = .off
    @Published private(set) var configurationIssue: String?

    let feedback = WirelessMicrophoneFeedback()
    var onAction: ((XiaomiButtonAction) -> Void)?
    var onLongRecording: (() throws -> Void)?
    var onPress: ((XiaomiRemoteButton) -> Void)?
    var onVoicePress: (() -> Void)?
    private var execution: Task<Void, Never>?
    private var heldKeys: [XiaomiRemoteButton: () -> Void] = [:]
    @Published private(set) var lastAction: String?
    private var pressedBindings: [XiaomiRemoteButton: XiaomiButtonBindings] = [:]
    var onVoiceRelease: (() -> Void)?

    private let input: any XiaomiRemoteInput
    private let output: any XiaomiRemoteKeyOutput
    private var destination: URL?
    private var permissions = PluginPermissionClient(require: { _ in
        throw PluginError.invalid("无线麦还无法请求系统权限。")
    })
    private var connected = false
    private var permissionCheck: Task<Void, Never>?
    private var downTasks: [XiaomiRemoteButton: Task<Void, Never>] = [:]
    private var singleTapTasks: [XiaomiRemoteButton: Task<Void, Never>] = [:]
    private var consumedReleases: Set<XiaomiRemoteButton> = []
    private let voiceInput = XiaomiVoiceInputSource()
    private var heldVoiceShortcut: XiaomiVoiceShortcut?
    private static let mappingPermissions: Set<HostPermissionID> = [.accessibility, .inputMonitoring]

    init(input: any XiaomiRemoteInput = XiaomiRemoteHID(),
         output: any XiaomiRemoteKeyOutput = XiaomiRemoteSystemKeys()) {
        self.input = input
        self.output = output
        input.onButtons = { [weak self] buttons in self?.receive(buttons) }
        input.onState = { [weak self] state in
            guard let self else { return }
            if self.inputState != state { self.inputState = state }
            if !state.acceptsReports { self.clearGestures() }
        }
    }

    func configure(destination: URL, permissions: PluginPermissionClient) {
        self.destination = destination
        self.permissions = permissions
        guard FileManager.default.fileExists(atPath: destination.path) else { return }
        do {
            let loaded = try JSONDecoder().decode(XiaomiRemotePreferences.self, from: Data(contentsOf: destination))
            try loaded.validate()
            preferences = loaded
        } catch {
            configurationIssue = "无法读取已保存的遥控器配置。可以重新设置。"
        }
    }

    func setMappingEnabled(_ enabled: Bool) throws {
        if enabled { try permissions.require(Self.mappingPermissions) }
        if preferences.mappingEnabled != enabled {
            var updated = preferences
            updated.mappingEnabled = enabled
            try save(updated)
        }
        restartInput()
    }

    func configurePushToTalk(_ trigger: XiaomiVoiceShortcut) throws {
        var needed: Set<HostPermissionID> = [.inputMonitoring]
        if trigger != .none { needed.insert(.accessibility) }
        try permissions.require(needed)
        try change { $0.voiceKeyMonitoring = true; $0.voiceShortcut = trigger }
        releaseVoiceShortcut()
        restartInput()
    }

    func setVoiceKeyMonitoring(_ enabled: Bool) throws {
        if enabled { try permissions.require([.inputMonitoring]) }
        try change { $0.voiceKeyMonitoring = enabled }
        restartInput()
    }

    func setHoldMode(_ mode: XiaomiHoldMode, for button: XiaomiRemoteButton) throws {
        try change { updated in
            var row = updated.mappings(for: button, profile: updated.selectedProfile)
            row.heldMode = mode
            if let id = updated.selectedProfile, let i = updated.profiles?.firstIndex(where: { $0.id == id }) {
                updated.profiles?[i].buttons[button.rawValue] = row
            } else { updated[button] = row }
        }
    }

    func setBinding(_ binding: XiaomiButtonBinding, button: XiaomiRemoteButton, gesture: XiaomiButtonGesture) throws {
        guard button != .voice else { return }
        try binding.validate()
        var updated = preferences
        if let id = updated.selectedProfile, let index = updated.profiles?.firstIndex(where: { $0.id == id }) {
            var mappings = updated.mappings(for: button, profile: id)
            mappings[gesture] = binding
            updated.profiles?[index].buttons[button.rawValue] = mappings
        } else {
            var mappings = updated[button]
            mappings[gesture] = binding
            updated[button] = mappings
        }
        try save(updated)
        cancelGestureTasks()
        consumedReleases = pressed
    }

    func setVoiceShortcut(_ shortcut: XiaomiVoiceShortcut) throws {
        if shortcut != .none { try permissions.require([.accessibility]) }
        var updated = preferences
        updated.voiceShortcut = shortcut
        try save(updated)
        releaseVoiceShortcut()
    }

    func setConnected(_ connected: Bool) {
        guard self.connected != connected else { return }
        self.connected = connected
        if !connected { releaseVoiceShortcut() }
        restartInput()
    }

    func pressVoiceShortcut() {
        let shortcut = preferences.voiceShortcut
        guard heldVoiceShortcut == nil, shortcut != .none, permissions.isAuthorized(.accessibility),
              !HotKeyRecordingSession.isRecording else { return }
        voiceInput.use(preferences.voiceInputSource)
        guard output.pressVoiceShortcut(shortcut) else { voiceInput.restore(); return }
        if shortcut == .functionTap { output.releaseVoiceShortcut(shortcut) }
        heldVoiceShortcut = shortcut
    }

    func releaseVoiceShortcut() {
        defer { voiceInput.restore() }
        guard let shortcut = heldVoiceShortcut else { return }
        heldVoiceShortcut = nil
        if shortcut == .functionTap {
            guard permissions.isAuthorized(.accessibility), output.pressVoiceShortcut(shortcut) else { return }
        }
        output.releaseVoiceShortcut(shortcut)
    }

    func validateHeldVoiceShortcut() {
        if heldVoiceShortcut != nil, !permissions.isAuthorized(.accessibility) { releaseVoiceShortcut() }
    }

    func require(_ permission: HostPermissionID) throws { try permissions.require([permission]) }
    func authorized(_ permission: HostPermissionID) -> Bool { permissions.isAuthorized(permission) }

    func change(_ edit: (inout XiaomiRemotePreferences) -> Void) throws {
        var next = preferences
        edit(&next)
        try next.validate()
        try save(next)
        cancelGestureTasks()
        consumedReleases = pressed
    }

    func importSettings(_ settings: XiaomiRemotePreferences) throws {
        try settings.validate()
        var next = settings
        // Import configuration only. Device access and physical takeover are local decisions.
        next.mappingEnabled = preferences.mappingEnabled
        next.voiceKeyMonitoring = preferences.voiceKeyMonitoring
        next.experimentalOpen = preferences.experimentalOpen
        next.rememberedDevices = preferences.rememberedDevices
        next.voiceShortcut = preferences.voiceShortcut
        try save(next)
        restartInput()
    }

    private func save(_ updated: XiaomiRemotePreferences) throws {
        guard let destination else { throw PluginError.invalid("无线麦还无法写入配置。") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(updated)
        try data.write(to: destination, options: .atomic)
        preferences = updated
        configurationIssue = nil
    }

    private func restartInput() {
        stopInput()
        guard connected, preferences.mappingEnabled || preferences.voiceKeyMonitoring == true else { return }
        guard hasMappingAccess else {
            inputState = .unavailable("请在权限管理中允许输入监控和辅助功能，然后重试按键映射。")
            return
        }
        if preferences.mappingEnabled { input.start() } else { input.startVoiceOnly() }
        permissionCheck = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                guard let self else { return }
                if !self.hasMappingAccess {
                    self.mappingAccessLost()
                    return
                }
            }
        }
    }

    private func stopInput() {
        permissionCheck?.cancel()
        permissionCheck = nil
        input.stop()
        feedback.hide()
        clearGestures()
    }

    private var hasMappingAccess: Bool {
        permissions.isAuthorized(.inputMonitoring) && (!preferences.mappingEnabled || permissions.isAuthorized(.accessibility))
    }

    private func mappingAccessLost() {
        stopInput()
        releaseVoiceShortcut()
        inputState = .unavailable("按键映射的系统权限已失效。恢复权限后可以重试。")
    }

    private func receive(_ buttons: Set<XiaomiRemoteButton>) {
        guard connected, inputState.acceptsReports else { return }
        guard hasMappingAccess else { mappingAccessLost(); return }
        let buttons = preferences.mappingEnabled ? buttons : buttons.intersection([.voice])
        let old = pressed
        guard old != buttons else { return }
        pressed = buttons
        for button in XiaomiRemoteButton.allCases {
            if old.contains(button), !buttons.contains(button) {
                if button == .voice { onVoiceRelease?() }
                else { release(button) }
            } else if buttons.contains(button), !old.contains(button) {
                if button == .voice { onVoicePress?() }
                else {
                    onPress?(button)
                    press(button)
                }
            }
        }
    }

    private func press(_ button: XiaomiRemoteButton) {
        let app = XiaomiApplicationAccess.front?.bundleIdentifier
        let binding = preferences.mappings(for: button, profile: preferences.activeProfile(application: app))
        pressedBindings[button] = binding
        if let pending = singleTapTasks.removeValue(forKey: button) {
            pending.cancel()
            consumedReleases.insert(button)
            perform(binding.doubleTap, for: button)
        } else if binding.hold.isConfigured {
            downTasks[button] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(self?.preferences.longPressMilliseconds ?? 550)) }
                catch { return }
                guard let self else { return }
                self.consumedReleases.insert(button)
                if binding.heldMode == .holdLong {
                    self.hold(binding.hold, for: button)
                } else {
                    self.perform(binding.hold, for: button)
                    if binding.heldMode == .repeatLong, self.canRepeat(binding.hold) { self.repeatTap(binding.hold, for: button) }
                }
            }
        } else if !binding.doubleTap.isConfigured {
            consumedReleases.insert(button)
            if binding.heldMode == .holdTap { hold(binding.tap, for: button) }
            else {
                perform(binding.tap, for: button)
                let mode = binding.heldMode ?? .automatic
                if canRepeat(binding.tap), mode == .repeatTap || (mode == .automatic && button.repeatsWhileHeld) {
                    repeatTap(binding.tap, for: button)
                }
            }
        }
    }

    private func release(_ button: XiaomiRemoteButton) {
        heldKeys.removeValue(forKey: button)?()
        downTasks.removeValue(forKey: button)?.cancel()
        let binding = pressedBindings.removeValue(forKey: button) ?? preferences[button]
        guard consumedReleases.remove(button) == nil else { return }
        if binding.doubleTap.isConfigured {
            singleTapTasks[button] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(self?.preferences.doubleTapMilliseconds ?? 300)) }
                catch { return }
                self?.singleTapTasks.removeValue(forKey: button)
                self?.perform(binding.tap, for: button)
            }
        } else {
            perform(binding.tap, for: button)
        }
    }

    private func canRepeat(_ binding: XiaomiButtonBinding) -> Bool {
        switch binding.action {
        case .standard, .volumeUp, .volumeDown, .scroll, .preset, .shortcut: true
        case .pointer: [.up,.down,.left,.right].contains(binding.pointer)
        default: false
        }
    }

    private func hold(_ binding: XiaomiButtonBinding, for button: XiaomiRemoteButton) {
        guard connected, hasMappingAccess, !HotKeyRecordingSession.isRecording else { return }
        guard let release = output.holdKey(binding, for: button) else {
            configurationIssue = "保持按键需要可按住的键盘动作。"
            return
        }
        heldKeys[button] = release
        reportAction(binding, button: button)
    }

    private func repeatTap(_ binding: XiaomiButtonBinding, for button: XiaomiRemoteButton) {
        downTasks[button] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(420))
                // Lost release reports cannot cause an unbounded stream of synthesized actions.
                for _ in 0..<120 {
                    guard let self, !Task.isCancelled else { return }
                    self.perform(binding, for: button)
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {}
        }
    }

    private func perform(_ binding: XiaomiButtonBinding, for button: XiaomiRemoteButton) {
        guard connected, inputState.acceptsReports, binding.isConfigured, !HotKeyRecordingSession.isRecording else { return }
        guard hasMappingAccess else { mappingAccessLost(); return }
        reportAction(binding, button: button)
        if [.sequence, .focus, .scroll, .phrase, .openApplication, .longRecording].contains(binding.action) {
            execution?.cancel()
            execution = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let steps = binding.action == .sequence ? binding.steps ?? [] : [binding]
                    for (index, step) in steps.enumerated() {
                        if index > 0 { try await Task.sleep(for: .milliseconds(120)) }
                        try Task.checkCancellation()
                        guard self.connected, self.inputState.acceptsReports, self.hasMappingAccess,
                              !HotKeyRecordingSession.isRecording else { return }
                        try await self.performStep(step, button: button)
                    }
                } catch is CancellationError {} catch { self.configurationIssue = error.localizedDescription }
            }
        } else { output.perform(binding, for: button) }
    }

    private func performStep(_ binding: XiaomiButtonBinding, button: XiaomiRemoteButton) async throws {
        let rule = XiaomiApplicationAccess.front?.bundleIdentifier.flatMap { preferences.applicationRules?[$0] }
        switch binding.action {
        case .focus: try XiaomiApplicationAccess.focus(rule: rule)
        case .scroll: XiaomiApplicationAccess.scroll(binding.scroll ?? .pageDown, rule: rule)
        case .phrase: if let phrase = binding.phrase { try XiaomiApplicationAccess.typePhrase(phrase) }
        case .openApplication:
            guard let id = binding.application, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
                throw PluginError.invalid("找不到已选择的应用。请重新选择。")
            }
            let target = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
            guard let action = binding.afterOpen, action != .activate else { return }
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(80))
                if target.isActive { break }
            }
            try Task.checkCancellation()
            guard target.isActive, connected, hasMappingAccess, !HotKeyRecordingSession.isRecording else { return }
            if action == .focus { try XiaomiApplicationAccess.focus(rule: preferences.applicationRules?[id]) }
            else if let shortcut = binding.shortcut { output.perform(.init(action: .shortcut, shortcut: shortcut), for: button) }
        case .longRecording: try onLongRecording?()
        case .sequence: break
        default: output.perform(binding, for: button)
        }
    }

    private func reportAction(_ binding: XiaomiButtonBinding, button: XiaomiRemoteButton) {
        let text = button.title + " · " + binding.summary
        lastAction = text
        onAction?(binding.action)
        if preferences.showFeedback == true { feedback.show(text) }
    }

    private func cancelGestureTasks() {
        execution?.cancel()
        execution = nil
        for release in heldKeys.values { release() }
        heldKeys.removeAll()
        pressedBindings.removeAll()
        for task in downTasks.values { task.cancel() }
        for task in singleTapTasks.values { task.cancel() }
        downTasks.removeAll()
        singleTapTasks.removeAll()
        consumedReleases.removeAll()
    }

    private func clearGestures() {
        let wasVoicePressed = pressed.contains(.voice)
        cancelGestureTasks()
        if !pressed.isEmpty { pressed.removeAll() }
        if wasVoicePressed { onVoiceRelease?() }
    }
}
