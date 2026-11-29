import Combine
import Foundation
import UntitledPluginSDK

@MainActor final class XiaomiRemoteControls: ObservableObject {
    @Published private(set) var preferences = XiaomiRemotePreferences()
    @Published private(set) var pressed: Set<XiaomiRemoteButton> = []
    @Published private(set) var inputState: XiaomiRemoteInputState = .off
    @Published private(set) var configurationIssue: String?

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
            if state != .active { self.clearGestures() }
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

    func setBinding(_ binding: XiaomiButtonBinding, button: XiaomiRemoteButton, gesture: XiaomiButtonGesture) throws {
        guard button != .voice else { return }
        try binding.validate()
        var updated = preferences
        var mappings = updated[button]
        mappings[gesture] = binding
        updated[button] = mappings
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
        guard heldVoiceShortcut == nil, shortcut != .none,
              permissions.isAuthorized(.accessibility), !HotKeyRecordingSession.isRecording,
              output.pressVoiceShortcut(shortcut) else { return }
        heldVoiceShortcut = shortcut
    }

    func releaseVoiceShortcut() {
        guard let shortcut = heldVoiceShortcut else { return }
        heldVoiceShortcut = nil
        output.releaseVoiceShortcut(shortcut)
    }

    func validateHeldVoiceShortcut() {
        if heldVoiceShortcut != nil, !permissions.isAuthorized(.accessibility) { releaseVoiceShortcut() }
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
        guard connected, preferences.mappingEnabled else { return }
        guard hasMappingAccess else {
            inputState = .unavailable("请在权限管理中允许输入监控和辅助功能，然后重试按键映射。")
            return
        }
        input.start()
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
        clearGestures()
    }

    private var hasMappingAccess: Bool {
        Self.mappingPermissions.allSatisfy { permissions.isAuthorized($0) }
    }

    private func mappingAccessLost() {
        stopInput()
        releaseVoiceShortcut()
        inputState = .unavailable("按键映射的系统权限已失效。恢复权限后可以重试。")
    }

    private func receive(_ buttons: Set<XiaomiRemoteButton>) {
        guard connected, inputState == .active else { return }
        guard hasMappingAccess else { mappingAccessLost(); return }
        let old = pressed
        guard old != buttons else { return }
        pressed = buttons
        for button in XiaomiRemoteButton.allCases {
            if old.contains(button), !buttons.contains(button) {
                if button == .voice { onVoiceRelease?() }
                else { release(button) }
            } else if buttons.contains(button), !old.contains(button), button != .voice {
                press(button)
            }
        }
    }

    private func press(_ button: XiaomiRemoteButton) {
        let binding = preferences[button]
        if let pending = singleTapTasks.removeValue(forKey: button) {
            pending.cancel()
            consumedReleases.insert(button)
            perform(binding.doubleTap, for: button)
        } else if binding.hold.isConfigured {
            downTasks[button] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(550)) }
                catch { return }
                guard let self else { return }
                self.consumedReleases.insert(button)
                self.perform(binding.hold, for: button)
            }
        } else if !binding.doubleTap.isConfigured {
            consumedReleases.insert(button)
            perform(binding.tap, for: button)
            let repeatable = binding.tap.action == .standard || binding.tap.action == .volumeUp || binding.tap.action == .volumeDown
            if button.repeatsWhileHeld && repeatable { repeatTap(binding.tap, for: button) }
        }
    }

    private func release(_ button: XiaomiRemoteButton) {
        downTasks.removeValue(forKey: button)?.cancel()
        guard consumedReleases.remove(button) == nil else { return }
        let binding = preferences[button]
        if binding.doubleTap.isConfigured {
            singleTapTasks[button] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch { return }
                self?.singleTapTasks.removeValue(forKey: button)
                self?.perform(binding.tap, for: button)
            }
        } else {
            perform(binding.tap, for: button)
        }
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
        guard connected, inputState == .active, binding.isConfigured, !HotKeyRecordingSession.isRecording else { return }
        guard hasMappingAccess else { mappingAccessLost(); return }
        output.perform(binding, for: button)
    }

    private func cancelGestureTasks() {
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
