import AppKit
import Combine
import Foundation

private struct PersistedAppState: Codable {
    var version: Int = 2
    var enabledFeatures: [FeatureID]
    var commands: [AppCommand]
}

@MainActor
package final class AppStore: ObservableObject {
    @Published package private(set) var enabledFeatures: Set<FeatureID> = []
    @Published package private(set) var commands: [AppCommand] = []
    @Published package private(set) var hotKeyErrors: [UUID: String] = [:]
    @Published package private(set) var hotKeysPaused = false
    @Published package private(set) var priorityHotKeysEnabled = false
    @Published package private(set) var priorityHotKeyStatus: String?
    @Published package private(set) var priorityHotKeyRecoveryNeeded = false
    @Published package private(set) var sideButtonRecoveryNeeded = false
    @Published package private(set) var modifierRecoveryNeeded = false
    package var shortcutRecoveryNeeded: Bool {
        priorityHotKeyRecoveryNeeded || sideButtonRecoveryNeeded || modifierRecoveryNeeded
    }
    @Published package var errorMessage: String?
    @Published package var requestedFeature: FeatureID?

    package var showMainWindow: () -> Void = {}
    package let runtime: FeatureRuntimeRegistry
    package let permissions: HostPermissionCenter

    private var windowShortcuts: [FeatureID: [ActionKind: [HotKey]]] = [:]
    private var shortcutRegistrationNotice: (commandID: UUID, message: String)?
    private var isPreparingForQuit = false
    package var allowsFeatureActivity: Bool { !isPreparingForQuit }

    package let directory: URL
    package var preferencesDirectory: URL { directory.appendingPathComponent("Preferences", isDirectory: true) }
    private var stateFileURL: URL { directory.appendingPathComponent("state.json") }
    private lazy var systemProxy = SystemProxyManager(
        journalURL: preferencesDirectory.appendingPathComponent("system-proxy.plist")
    )

    private let hotKeys: HotKeyManager
    private let shortcutDefaults: UserDefaults
    private let isolatedShortcutDomain: String?
    private let priorityDriver: PriorityHotKeyDriver
    private let sideButtonDriver: PriorityHotKeyDriver
    private let modifierDriver: PriorityHotKeyDriver
    private var priorityFailure: String?
    private var sideButtonFailure: String?
    private var modifierFailure: String?

    private lazy var modifierKeys = ModifierShortcutMonitor(
        driver: modifierDriver,
        access: { [weak self] in self?.permissions.hasShortcutRoutingAccess() == true },
        ignoreEvent: { [weak self] event in self?.runtime.ignoresShortcutEvent(event) == true },
        failed: { [weak self] reason in
            self?.modifierFailure = reason
            self?.reloadHotKeys()
        }
    )

    private lazy var sideButtons = PriorityHotKeyMonitor(
        driver: sideButtonDriver,
        channel: .sideButtons,
        accessAllowed: { [weak self] in self?.permissions.hasShortcutRoutingAccess() == true },
        ignoreEvent: { [weak self] event in
            event.getIntegerValueField(.eventSourceUnixProcessID) != 0
                || self?.runtime.ignoresShortcutEvent(event) == true
        },
        noteOwnership: { [weak self] code, _ in self?.publishRuntimeEvent(.shortcutOwned(code, mouse: true)) },
        ownershipChanged: { [weak self] in self?.publishRuntimeEvent(.shortcutOwnershipChanged) },
        failed: { [weak self] message in
            self?.sideButtonFailure = message
            self?.reloadHotKeys()
        }
    )

    private lazy var priorityHotKeys = PriorityHotKeyMonitor(
        driver: priorityDriver,
        accessAllowed: { [weak self] in self?.permissions.hasShortcutRoutingAccess() == true },
        ignoreEvent: { [weak self] event in
            event.getIntegerValueField(.eventSourceUnixProcessID) != 0
                || self?.runtime.ignoresShortcutEvent(event) == true
        },
        noteOwnership: { [weak self] code, _ in self?.publishRuntimeEvent(.shortcutOwned(code, mouse: false)) },
        ownershipChanged: { [weak self] in self?.publishRuntimeEvent(.shortcutOwnershipChanged) },
        failed: { [weak self] message in
            self?.priorityFailure = message
            self?.reloadHotKeys()
        }
    )

    private var recordingObserver: AnyCancellable?
    private var shortcutPermissionObserver: AnyCancellable?
    private var activationObserver: AnyCancellable?
    private var workspaceRecoveryObserver: AnyCancellable?
    private let priorityRecoverySleep: @MainActor (Duration) async throws -> Void
    private var priorityRecoveryTask: Task<Void, Never>?
    private var priorityRecoveryGeneration: UInt64 = 0
    package static let priorityRecoveryDelays: [Duration] = [
        .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2),
        .seconds(4), .seconds(8), .seconds(16), .seconds(30),
    ]
    package var priorityRecoveryIsScheduled: Bool { priorityRecoveryTask != nil }

    package init(
        runtime: FeatureRuntimeRegistry,
        directory: URL? = nil,
        permissions: HostPermissionCenter,
        shortcutDefaults: UserDefaults? = nil,
        priorityHotKeyDriver: PriorityHotKeyDriver? = nil,
        ordinaryHotKeyDriver: HotKeyManager.Driver? = nil,
        sideButtonDriver: PriorityHotKeyDriver? = nil,
        modifierDriver: PriorityHotKeyDriver? = nil,
        priorityRecoverySleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.runtime = runtime
        self.permissions = permissions
        self.hotKeys = HotKeyManager(driver: ordinaryHotKeyDriver)
        self.priorityRecoverySleep = priorityRecoverySleep

        let resolvedDir: URL
        if let directory {
            resolvedDir = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            resolvedDir = support.appendingPathComponent(HostInfo.name, isDirectory: true)
        }
        self.directory = resolvedDir

        if let shortcutDefaults {
            self.shortcutDefaults = shortcutDefaults
            self.isolatedShortcutDomain = nil
        } else if directory != nil {
            let domain = HostInfo.bundleIdentifier + ".shortcuts.isolated." + UUID().uuidString
            self.shortcutDefaults = UserDefaults(suiteName: domain)!
            self.isolatedShortcutDomain = domain
        } else {
            self.shortcutDefaults = .standard
            self.isolatedShortcutDomain = nil
        }

        self.priorityDriver = priorityHotKeyDriver ?? (directory == nil ? .native : .unavailable)
        self.sideButtonDriver = sideButtonDriver ?? (directory == nil ? .native(for: .sideButtons) : .unavailable)
        self.modifierDriver = modifierDriver ?? (directory == nil ? .native(for: .modifierOnly) : .unavailable)
        self.priorityHotKeysEnabled = self.shortcutDefaults.bool(forKey: "shortcuts.priorityEnabled")

        loadState()
        setupObservers()
        reloadHotKeys()
        publishRuntimeEvent(.featuresChanged)
    }

    deinit {
        priorityRecoveryTask?.cancel()
        if let isolatedShortcutDomain {
            UserDefaults.standard.removePersistentDomain(forName: isolatedShortcutDomain)
        }
    }

    // MARK: - Feature State

    package func isEnabled(_ feature: FeatureID) -> Bool {
        allowsFeatureActivity && enabledFeatures.contains(feature)
    }

    package func setEnabled(_ feature: FeatureID, _ enabled: Bool) {
        if enabled {
            guard enabledFeatures.insert(feature).inserted else { return }
        } else {
            guard enabledFeatures.remove(feature) != nil else { return }
        }
        saveState()
        runtime.didSetEnabled(feature, enabled: enabled, in: self)
        reloadHotKeys()
        publishRuntimeEvent(.featuresChanged)
    }

    package func commands(for feature: FeatureID) -> [AppCommand] {
        commands.filter { $0.featureID == feature }
    }

    package func presentation(for action: ActionKind) -> ActionPresentation {
        runtime.presentation(for: action)
    }

    package func title(for command: AppCommand) -> String {
        let trimmed = command.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? presentation(for: command.action).title : trimmed
    }

    package func addCommand(_ command: AppCommand) throws {
        try validateCommand(command)
        commands.append(command)
        saveState()
        reloadHotKeys()
        updateShortcutRegistrationNotice(for: command.id)
    }

    package func updateCommand(_ command: AppCommand) throws {
        guard let index = commands.firstIndex(where: { $0.id == command.id }) else {
            throw PluginError.invalid("找不到要更新的快捷键命令。")
        }
        try validateCommand(command)
        commands[index] = command
        saveState()
        reloadHotKeys()
        updateShortcutRegistrationNotice(for: command.id)
    }

    private func updateShortcutRegistrationNotice(for commandID: UUID) {
        if let err = hotKeyErrors[commandID] {
            let message = "操作已保存，但快捷键未生效：\(err)"
            shortcutRegistrationNotice = (commandID, message)
            errorMessage = message
        }
    }

    package func deleteCommand(_ id: UUID) {
        commands.removeAll { $0.id == id }
        saveState()
        reloadHotKeys()
    }

    private func validateCommand(_ command: AppCommand) throws {
        if command.action.needsTarget {
            try command.action.validateTarget(command.target)
        }
        if command.isEnabled {
            try command.hotKey?.validate(allowedInputs: command.featureID.allowedShortcutInputs)
        }
        if let key = command.hotKey, command.isEnabled {
            let conflict = commands.first { other in
                other.id != command.id
                    && other.isEnabled
                    && isEnabled(other.featureID)
                    && other.hotKey?.identity == key.identity
                    && runtime.shortcutRegistration(for: other, key: key) == .exclusive
                    && runtime.shortcutRegistration(for: command, key: key) == .exclusive
            }
            if let conflict {
                throw PluginError.invalid("快捷键「\(key.display)」已被「\(title(for: conflict))」占用。")
            }
        }
    }

    // MARK: - Execution & Clients

    package func run(_ command: AppCommand) {
        guard isEnabled(command.featureID) else {
            errorMessage = "请先启用「\(command.featureID.title)」。"
            return
        }
        Task {
            do {
                try await runtime.perform(command, in: self)
            } catch {
                handleExecutionError(error)
            }
        }
    }

    package func handleExecutionError(_ error: Error) {
        if error is HostPermissionError { return }
        if error is CancellationError { return }
        errorMessage = error.localizedDescription
    }

    package func permissionClient(for feature: FeatureID) -> PluginPermissionClient {
        PluginPermissionClient(
            isAuthorized: { [weak self] id in
                guard let self else { return false }
                return self.permissions.isAuthorized(id, for: feature, isEnabled: self.isEnabled(feature))
            },
            require: { [weak self] ids in
                guard let self else { throw PluginError.invalid("应用已关闭。") }
                try self.permissions.require(ids, for: feature, isEnabled: self.isEnabled(feature))
            }
        )
    }

    package func systemProxyClient(for feature: FeatureID) -> PluginSystemProxyClient {
        PluginSystemProxyClient(
            apply: { [weak self] port in
                guard let self, self.isEnabled(feature) else {
                    throw PluginError.invalid("\(feature.title)已停用。")
                }
                try self.systemProxy.apply(owner: feature.rawValue, port: port)
            },
            restore: { [weak self] in
                try self?.systemProxy.restore(owner: feature.rawValue)
            },
            isPending: { [weak self] in
                self?.systemProxy.isPending(for: feature.rawValue) ?? false
            },
            requestRecoveryAuthorization: { [weak self] in
                await self?.permissions.request(.systemProxy)
            }
        )
    }

    package func publishRuntimeEvent(_ event: FeatureRuntimeEvent) {
        runtime.receive(event, in: self)
    }

    // MARK: - Lifecycle

    package func launch(arguments: [String]) async {
        guard allowsFeatureActivity else { return }
        do { try systemProxy.restore(owner: nil) }
        catch { errorMessage = "未能恢复上次的系统代理：\(error.localizedDescription)" }
        publishRuntimeEvent(.willLaunch(arguments))
        if allowsFeatureActivity {
            publishRuntimeEvent(.didLaunch(arguments))
        }
    }

    package func prepareForQuit() async -> Bool {
        isPreparingForQuit = true
        cancelPriorityRecovery()
        priorityHotKeyRecoveryNeeded = false
        hotKeys.clear()
        priorityHotKeys.shutdown()
        sideButtons.shutdown()
        modifierKeys.clear()
        let ready = await runtime.prepareForQuit()
        if !ready {
            isPreparingForQuit = false
            reloadHotKeys()
            publishRuntimeEvent(.featuresChanged)
        }
        return ready
    }

    /// Restores shortcut ownership when an in-app update had to stop features for
    /// quit preparation but could not launch its replacement helper.
    package func cancelPreparedQuit() {
        guard isPreparingForQuit else { return }
        isPreparingForQuit = false
        reloadHotKeys()
        publishRuntimeEvent(.featuresChanged)
    }

    // MARK: - Shortcuts & Routing

    package func matchesWindowShortcut(keyCode: UInt32, modifiers: UInt32, action: ActionKind, feature: FeatureID) -> Bool {
        guard allowsFeatureActivity, isEnabled(feature) else { return false }
        return windowShortcuts[feature]?[action]?.contains { $0.keyCode == keyCode && $0.modifiers == modifiers } == true
    }

    package func setHotKeysPaused(_ paused: Bool) {
        guard hotKeysPaused != paused else { return }
        hotKeysPaused = paused
        reloadHotKeys()
    }

    package func setPriorityHotKeysEnabled(_ enabled: Bool) {
        guard priorityHotKeysEnabled != enabled else { return }
        priorityHotKeysEnabled = enabled
        shortcutDefaults.set(enabled, forKey: "shortcuts.priorityEnabled")
        reloadHotKeys()
    }

    package func retryHotKeys() {
        priorityFailure = nil
        sideButtonFailure = nil
        modifierFailure = nil
        reloadHotKeys()
    }

    package func refreshShortcutBindings() { reloadHotKeys() }

    package func routeShortcutInput(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if priorityHotKeys.handle(type, event) { return true }
        return sideButtons.handle(type, event)
    }

    package func ownsShortcutInput(_ code: UInt32, mouse: Bool) -> Bool {
        mouse ? sideButtons.ownsKey(code) : priorityHotKeys.ownsKey(code)
    }

    package var hasOutstandingShortcutInput: Bool {
        priorityHotKeys.hasOutstandingKeys || sideButtons.hasOutstandingKeys || modifierKeys.hasOutstandingKeys
    }

    package func registerTemporaryShortcut(
        _ key: HotKey,
        feature: FeatureID,
        action: ActionKind,
        onPress: @escaping () -> Void
    ) -> (() -> Void)? {
        guard isEnabled(feature), !hotKeysPaused, !HotKeyRecordingSession.isRecording else { return nil }
        return try? hotKeys.registerScoped(key, action: onPress)
    }

    private func reloadHotKeys(resetRecovery: Bool = true) {
        guard allowsFeatureActivity else { return }
        publishRuntimeEvent(.willReloadShortcuts)
        hotKeys.clear()
        priorityHotKeys.clear()
        sideButtons.clear()
        modifierKeys.clear()
        windowShortcuts.removeAll()

        var errors: [UUID: String] = [:]
        priorityHotKeyRecoveryNeeded = false
        sideButtonRecoveryNeeded = false
        modifierRecoveryNeeded = false
        priorityHotKeyStatus = nil

        guard !hotKeysPaused, !HotKeyRecordingSession.isRecording else {
            hotKeyErrors = errors
            cancelPriorityRecovery()
            publishRuntimeEvent(.didReloadShortcuts)
            return
        }

        let activeCommands = commands.filter { cmd in
            cmd.isEnabled && isEnabled(cmd.featureID) && runtime.includesShortcut(cmd) && runtime.permitsShortcut(cmd)
        }

        var ordinaryBindings: [(AppCommand, HotKey)] = []
        var priorityBindings: [(AppCommand, HotKey)] = []
        var sideButtonBindings: [(AppCommand, HotKey)] = []
        var modifierBindings: [(AppCommand, HotKey)] = []

        for cmd in activeCommands {
            guard let key = cmd.hotKey else { continue }
            if runtime.shortcutRegistration(for: cmd, key: key) == .window {
                windowShortcuts[cmd.featureID, default: [:]][cmd.action, default: []].append(key)
                continue
            }
            if key.mouseButton != nil {
                sideButtonBindings.append((cmd, key))
            } else if key.isStandaloneModifier {
                modifierBindings.append((cmd, key))
            } else if priorityHotKeysEnabled {
                priorityBindings.append((cmd, key))
            } else {
                ordinaryBindings.append((cmd, key))
            }
        }

        var priorityRegisteredCount = 0
        for (cmd, key) in priorityBindings {
            if let failure = priorityFailure {
                priorityHotKeyRecoveryNeeded = true
                priorityHotKeyStatus = failure
                ordinaryBindings.append((cmd, key))
                continue
            }
            let gesture = runtime.shortcutGesture(for: cmd, channel: .eventTap, in: self)
            do {
                try priorityHotKeys.register(
                    key,
                    allowed: { [weak self] in self?.isEnabled(cmd.featureID) == true },
                    onRelease: gesture?.release,
                    onCancel: gesture?.cancel,
                    action: { [weak self] in
                        guard let self else { return }
                        if let gesture {
                            do { try gesture.press() } catch { self.handleExecutionError(error) }
                        } else {
                            self.run(cmd)
                        }
                    }
                )
                priorityRegisteredCount += 1
            } catch {
                priorityHotKeyRecoveryNeeded = true
                priorityHotKeyStatus = priorityFailure ?? error.localizedDescription
                ordinaryBindings.append((cmd, key))
            }
        }
        if priorityHotKeysEnabled, priorityRegisteredCount > 0, !priorityHotKeyRecoveryNeeded {
            priorityHotKeyStatus = "优先模式已启用 · \(priorityRegisteredCount) 个快捷键"
        }

        for (cmd, key) in ordinaryBindings {
            let gesture = runtime.shortcutGesture(for: cmd, channel: .ordinary, in: self)
            let exclusive = runtime.shortcutRegistration(for: cmd, key: key) == .exclusive
            do {
                try hotKeys.register(
                    key,
                    exclusive: exclusive,
                    onRelease: gesture?.release,
                    action: { [weak self] in
                        guard let self else { return }
                        if let gesture {
                            do { try gesture.press() } catch { self.handleExecutionError(error) }
                        } else {
                            self.run(cmd)
                        }
                    }
                )
            } catch {
                errors[cmd.id] = error.localizedDescription
            }
        }

        for (cmd, key) in sideButtonBindings {
            let gesture = runtime.shortcutGesture(for: cmd, channel: .eventTap, in: self)
            do {
                try sideButtons.register(
                    key,
                    allowed: { [weak self] in self?.isEnabled(cmd.featureID) == true },
                    onRelease: gesture?.release,
                    onCancel: gesture?.cancel,
                    action: { [weak self] in
                        guard let self else { return }
                        if let gesture {
                            do { try gesture.press() } catch { self.handleExecutionError(error) }
                        } else {
                            self.run(cmd)
                        }
                    }
                )
            } catch {
                sideButtonRecoveryNeeded = true
                errors[cmd.id] = sideButtonFailure ?? error.localizedDescription
            }
        }

        for (cmd, key) in modifierBindings {
            let gesture = runtime.shortcutGesture(for: cmd, channel: .modifier, in: self)
            do {
                try modifierKeys.register(
                    key,
                    allowed: { [weak self] in self?.isEnabled(cmd.featureID) == true },
                    onRelease: gesture?.release,
                    onCancel: gesture?.cancel,
                    action: { [weak self] in
                        guard let self else { return }
                        if let gesture {
                            do { try gesture.press() } catch { self.handleExecutionError(error) }
                        } else {
                            self.run(cmd)
                        }
                    }
                )
            } catch {
                modifierRecoveryNeeded = true
                errors[cmd.id] = modifierFailure ?? error.localizedDescription
            }
        }

        hotKeyErrors = errors
        if let notice = shortcutRegistrationNotice, errors[notice.commandID] == nil {
            if errorMessage == notice.message { errorMessage = nil }
            shortcutRegistrationNotice = nil
        }
        if shortcutRecoveryNeeded, permissions.hasShortcutRoutingAccess() {
            if resetRecovery {
                cancelPriorityRecovery()
                schedulePriorityRecovery()
            }
        } else {
            cancelPriorityRecovery()
        }
        publishRuntimeEvent(.didReloadShortcuts)
    }

    private func schedulePriorityRecovery() {
        guard priorityRecoveryTask == nil else { return }
        priorityRecoveryGeneration &+= 1
        let generation = priorityRecoveryGeneration
        priorityRecoveryTask = Task { [weak self] in
            for delay in Self.priorityRecoveryDelays {
                do { try await self?.priorityRecoverySleep(delay) } catch { return }
                guard let self, self.priorityRecoveryGeneration == generation, self.shortcutRecoveryNeeded else { return }
                if self.permissions.hasShortcutRoutingAccess() {
                    self.priorityFailure = nil
                    self.sideButtonFailure = nil
                    self.modifierFailure = nil
                    self.reloadHotKeys(resetRecovery: false)
                    if !self.shortcutRecoveryNeeded { return }
                }
            }
            if let self, self.priorityRecoveryGeneration == generation {
                self.priorityRecoveryTask = nil
            }
        }
    }

    private func cancelPriorityRecovery() {
        priorityRecoveryGeneration &+= 1
        priorityRecoveryTask?.cancel()
        priorityRecoveryTask = nil
    }

    private func setupObservers() {
        recordingObserver = NotificationCenter.default.publisher(for: HotKeyRecordingSession.changed).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.reloadHotKeys() }
        }
        shortcutPermissionObserver = permissions.$statuses.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shortcutRecoveryNeeded, self.permissions.hasShortcutRoutingAccess() else { return }
                self.retryHotKeys()
            }
        }
        activationObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.shortcutRecoveryNeeded else { return }
                    self.permissions.refresh(HostPermissionCenter.shortcutRoutingPermissions)
                    if self.permissions.hasShortcutRoutingAccess() { self.retryHotKeys() }
                }
            }
        workspaceRecoveryObserver = Publishers.Merge(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification),
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
        )
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.shortcutRecoveryNeeded else { return }
                    self.retryHotKeys()
                }
            }
    }

    // MARK: - Persistence (Clean v0.20.0, no legacy fallback)

    private func loadState() {
        if let data = try? Data(contentsOf: stateFileURL),
           let state = try? JSONDecoder().decode(PersistedAppState.self, from: data),
           state.version == 2 {
            enabledFeatures = Set(state.enabledFeatures)
            commands = state.commands
            return
        }
        enabledFeatures = Set(FeatureID.allCases.filter(\.defaultEnabled))
        commands = runtime.defaultCommands
        saveState()
    }

    private func saveState() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let state = PersistedAppState(
                version: 2,
                enabledFeatures: FeatureID.allCases.filter { enabledFeatures.contains($0) },
                commands: commands
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: stateFileURL, options: .atomic)
        } catch {
            errorMessage = "无法保存应用配置：\(error.localizedDescription)"
        }
    }
}
