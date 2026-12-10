import Combine
import CoreGraphics
import Foundation
import UntitledCore

extension ActionKind {
    package static let sharePeripherals = Self(rawValue: "sharePeripherals")
    package static let switchPeripheralControl = Self(rawValue: "switchPeripheralControl")
    package static let stopPeripheralSharing = Self(rawValue: "stopPeripheralSharing")
}

@MainActor package final class PeripheralSharingFeature: FeatureModule {
    private nonisolated static let labels: [ActionKind: ActionPresentation] = [
        .sharePeripherals: .init(title: "启动或停止键鼠共享", symbol: "display.2"),
        .switchPeripheralControl: .init(title: "切换键鼠控制目标", symbol: "keyboard"),
        .stopPeripheralSharing: .init(title: "停止全部键鼠共享", symbol: "stop.circle"),
    ]
    nonisolated static let presentation = labels.mapValues { label in
        var value = label
        value.detail = "已配对 Mac 的键鼠共享操作"
        value.bindingHelp = "使用外设共享中已配对的设备。切换控制需要两端明确开启外设共享；停止操作始终释放键鼠和麦克风。"
        return value
    }

    package let featureID: FeatureID = .peripheralSharing
    package let actions = Set(PeripheralSharingFeature.presentation.keys)
    package var actionPresentation: [ActionKind: ActionPresentation] { Self.presentation }
    package var defaultCommands: [AppCommand] {
        [
            AppCommand(featureID: .peripheralSharing, templateID: "sharing.toggle", title: "启动或停止键鼠共享", action: .sharePeripherals),
            AppCommand(featureID: .peripheralSharing, templateID: "sharing.switch", title: "切换键鼠控制目标", action: .switchPeripheralControl),
            AppCommand(featureID: .peripheralSharing, templateID: "sharing.stop", title: "停止全部键鼠共享", action: .stopPeripheralSharing),
        ]
    }

    private let forwardCopiedImage: (PeripheralSharingController, Data, Int) -> Void
    private let defaults: UserDefaults
    private var ownedDomain: String?
    private var _controller: PeripheralSharingController?
    private var policyObserver: AnyCancellable?
    private var setup: SharingSetupSession?
    #if DEBUG
    private var acceptance: SharingAcceptance?
    #endif

    package var isRunning: Bool { _controller?.isRunning == true }
    package var statusSummary: String {
        guard let controller = _controller, controller.isRunning else { return "待命" }
        return controller.peerName ?? "等待连接"
    }

    package convenience init(defaults: UserDefaults? = nil, isolated: Bool = false) {
        self.init(defaults: defaults, isolated: isolated, forwardCopiedImage: {
            $0.shareCopiedScreenshot($1, changeCount: $2)
        })
    }

    package static func isolatedDirectoryForLaunch() -> URL? {
        #if DEBUG
        SharingAcceptance.pluginDirectoryForLaunch()
        #else
        nil
        #endif
    }

    init(
        defaults: UserDefaults?,
        isolated: Bool,
        forwardCopiedImage: @escaping (PeripheralSharingController, Data, Int) -> Void
    ) {
        self.forwardCopiedImage = forwardCopiedImage
        if let defaults {
            self.defaults = defaults
        } else if isolated {
            let domain = HostInfo.bundleIdentifier + ".sharing.isolated." + UUID().uuidString
            self.defaults = UserDefaults(suiteName: domain)!
            self.ownedDomain = domain
        } else {
            self.defaults = .standard
        }
    }

    deinit {
        if let ownedDomain {
            UserDefaults.standard.removePersistentDomain(forName: ownedDomain)
        }
    }

    func storageDefaults() -> UserDefaults { defaults }

    func controller(in host: AppStore) -> PeripheralSharingController {
        if let existing = _controller { return existing }
        let controller = PeripheralSharingController(defaults: defaults, pairingPluginID: featureID.rawValue)
        controller.isAllowed = { [weak host] in host?.isEnabled(.peripheralSharing) == true }
        controller.requirePermissions = { [weak host] ids in
            guard let host else { throw PluginError.invalid("应用已关闭。") }
            try host.permissionClient(for: .peripheralSharing).require(ids)
        }
        controller.reportError = { [weak host] in host?.handleExecutionError($0) }
        controller.configurePriorityShortcutRouting(
            route: { [weak host] type, event in host?.routeShortcutInput(type, event) ?? false },
            ownsKey: { [weak host] in host?.ownsShortcutInput($0, mouse: false) ?? false },
            ownsButton: { [weak host] in host?.ownsShortcutInput($0, mouse: true) ?? false },
            hasKeys: { [weak host] in host?.hasOutstandingShortcutInput ?? false }
        )
        policyObserver = Publishers.CombineLatest(
            controller.$control.removeDuplicates(),
            controller.$keyboardMouseEnabled.removeDuplicates()
        ).dropFirst().sink { [weak host] _ in
            Task { @MainActor [weak host] in host?.publishRuntimeEvent(.shortcutPolicyChanged) }
        }
        _controller = controller
        return controller
    }

    package func receive(_ event: FeatureRuntimeEvent, in host: AppStore) {
        switch event {
        case .shortcutOwned(let code, let mouse):
            _controller?.notePriorityShortcutOwnership(code, mouse: mouse)
        case .shortcutOwnershipChanged:
            _controller?.priorityShortcutOwnershipChanged()
        case .copiedImage(let data, let count):
            if let controller = _controller, controller.isRunning, host.isEnabled(.peripheralSharing) {
                forwardCopiedImage(controller, data, count)
            }
        case .didLaunch(let arguments):
            do {
                #if DEBUG
                if let directory = Self.argument("--sharing-acceptance", in: arguments), acceptance == nil {
                    acceptance = try SharingAcceptance(store: host, runtime: self, directory: directory)
                    return
                }
                #endif
                if let profile = Self.argument("--sharing-setup", in: arguments) {
                    guard setup == nil else { return }
                    let session = try SharingSetupSession(store: host, runtime: self, profileURL: profile)
                    setup = session
                    try session.confirmAndStart(profileURL: profile)
                } else if !arguments.contains("--sharing-acceptance"),
                          host.isEnabled(.peripheralSharing),
                          defaults.bool(forKey: "sharing.sessionEnabled") {
                    try controller(in: host).restoreUserSessionIfRequested()
                }
            } catch {
                host.handleExecutionError(error)
            }
        default: break
        }
    }

    private static func argument(_ flag: String, in args: [String]) -> URL? {
        guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: flag == "--sharing-acceptance")
    }

    package func didSetEnabled(_ enabled: Bool, in host: AppStore) {
        if !enabled {
            defaults.set(false, forKey: "sharing.sessionEnabled")
            setup?.stopReporting(); setup = nil
            #if DEBUG
            acceptance?.stop(); acceptance = nil
            #endif
            _controller?.stopUserSession()
        }
    }

    package func prepareForQuit() async -> Bool {
        #if DEBUG
        acceptance?.stop(); acceptance = nil
        #endif
        setup?.stopReporting(); setup = nil
        _controller?.stop()
        return true
    }

    package func ignoresShortcutEvent(_ event: CGEvent) -> Bool { SharingInput.isHostShortcutReplay(event) }
    package func reservesShortcut(_ key: HotKey) -> Bool { _controller?.reservesPriorityShortcut(key) == true }

    package func permitsShortcut(_ command: AppCommand) -> Bool {
        if let controller = _controller {
            guard !controller.reservesPriorityShortcut(command.hotKey) else { return false }
            return command.action == .stopPeripheralSharing || controller.allowsLocalPriorityShortcuts
        }
        return true
    }

    package func shortcutGesture(for command: AppCommand, channel: FeatureShortcutChannel, in host: AppStore) -> FeatureShortcutGesture? {
        guard channel == .eventTap, command.action == .switchPeripheralControl else { return nil }
        var armed = false
        return FeatureShortcutGesture(
            press: { armed = true },
            release: { [weak self, weak host] in
                guard armed else { return }
                armed = false
                guard let self, let host, host.isEnabled(.peripheralSharing) else { return }
                do { try self.perform(command.action, in: host) }
                catch { host.handleExecutionError(error) }
            },
            cancel: { armed = false }
        )
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        try perform(command.action, in: host)
    }

    package func toggle(in host: AppStore) throws {
        try perform(.sharePeripherals, in: host)
    }

    package func perform(_ action: ActionKind, in host: AppStore) throws {
        guard host.isEnabled(.peripheralSharing) else {
            throw PluginError.invalid("请先启用外设共享。")
        }
        let controller = controller(in: host)
        switch action {
        case .sharePeripherals:
            if controller.isRunning { controller.stopUserSession() } else { try controller.startUserSession() }
        case .switchPeripheralControl:
            controller.toggleControl()
        case .stopPeripheralSharing:
            controller.stopUserSession()
        default:
            throw PluginError.invalid("不支持的外设共享操作。")
        }
    }
}
