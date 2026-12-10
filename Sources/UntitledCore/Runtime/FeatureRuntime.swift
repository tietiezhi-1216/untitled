import CoreGraphics
import Foundation

package enum FeatureRuntimeEvent {
    case featuresChanged
    case willLaunch([String])
    case didLaunch([String])
    case willReloadShortcuts
    case didReloadShortcuts
    case shortcutPolicyChanged
    case shortcutOwned(UInt32, mouse: Bool)
    case shortcutOwnershipChanged
    case copiedImage(Data, changeCount: Int)
}

package enum FeatureShortcutChannel { case ordinary, modifier, eventTap }
package enum FeatureShortcutRegistration { case exclusive, shared, window }

package struct FeatureShortcutGesture {
    package let press: () throws -> Void
    package var release: (() -> Void)?
    package var cancel: (() -> Void)?

    package init(press: @escaping () throws -> Void, release: (() -> Void)? = nil, cancel: (() -> Void)? = nil) {
        self.press = press
        self.release = release
        self.cancel = cancel
    }
}

/// Clean contract for each built-in feature module in the modular monolith.
@MainActor package protocol FeatureModule: AnyObject {
    var featureID: FeatureID { get }
    var actions: Set<ActionKind> { get }
    var actionPresentation: [ActionKind: ActionPresentation] { get }
    var defaultCommands: [AppCommand] { get }

    func perform(_ command: AppCommand, in host: AppStore) async throws
    func shortcutGesture(for command: AppCommand, channel: FeatureShortcutChannel, in host: AppStore) -> FeatureShortcutGesture?
    func includesShortcut(_ command: AppCommand) -> Bool
    func shortcutRegistration(for command: AppCommand, key: HotKey) -> FeatureShortcutRegistration
    func permitsShortcut(_ command: AppCommand) -> Bool
    func reservesShortcut(_ key: HotKey) -> Bool
    func ignoresShortcutEvent(_ event: CGEvent) -> Bool
    func receive(_ event: FeatureRuntimeEvent, in host: AppStore)
    func didSetEnabled(_ enabled: Bool, in host: AppStore)
    func prepareForQuit() async -> Bool
}

package extension FeatureModule {
    var actionPresentation: [ActionKind: ActionPresentation] { [:] }
    var defaultCommands: [AppCommand] { [] }
    func shortcutGesture(for command: AppCommand, channel: FeatureShortcutChannel, in host: AppStore) -> FeatureShortcutGesture? { nil }
    func includesShortcut(_ command: AppCommand) -> Bool { true }
    func shortcutRegistration(for command: AppCommand, key: HotKey) -> FeatureShortcutRegistration { .exclusive }
    func permitsShortcut(_ command: AppCommand) -> Bool { true }
    func reservesShortcut(_ key: HotKey) -> Bool { false }
    func ignoresShortcutEvent(_ event: CGEvent) -> Bool { false }
    func receive(_ event: FeatureRuntimeEvent, in host: AppStore) {}
    func didSetEnabled(_ enabled: Bool, in host: AppStore) {}
    func prepareForQuit() async -> Bool { true }
}

@MainActor package final class FeatureRuntimeRegistry {
    private let modules: [any FeatureModule]
    private let byFeature: [FeatureID: any FeatureModule]
    private let owners: [ActionKind: any FeatureModule]
    private let catalog: [ActionKind: ActionPresentation]

    package init(_ modules: [any FeatureModule] = []) {
        var byFeature: [FeatureID: any FeatureModule] = [:]
        var owners: [ActionKind: any FeatureModule] = [:]
        var catalog = ActionKind.hostPresentation
        for module in modules {
            precondition(byFeature[module.featureID] == nil, "Duplicate feature module: \(module.featureID.rawValue)")
            byFeature[module.featureID] = module
            for action in module.actions {
                precondition(owners[action] == nil && !ActionExecutor.actions.contains(action),
                             "Duplicate action owner: \(action.rawValue)")
                owners[action] = module
            }
            for (action, presentation) in module.actionPresentation {
                catalog[action] = presentation
            }
        }
        self.modules = modules
        self.byFeature = byFeature
        self.owners = owners
        self.catalog = catalog
    }

    package func module(for featureID: FeatureID) -> (any FeatureModule)? { byFeature[featureID] }
    package func owner(for action: ActionKind) -> (any FeatureModule)? { owners[action] }
    package func presentation(for action: ActionKind) -> ActionPresentation {
        catalog[action] ?? ActionPresentation(title: action.rawValue, symbol: "command")
    }
    package var defaultCommands: [AppCommand] {
        modules.flatMap(\.defaultCommands)
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        if ActionExecutor.actions.contains(command.action) {
            try await ActionExecutor.execute(command, showMainWindow: host.showMainWindow)
            return
        }
        guard let module = owners[command.action] else {
            throw PluginError.invalid("未注册的操作：\(command.action.rawValue)")
        }
        try await module.perform(command, in: host)
    }

    package func shortcutGesture(for command: AppCommand, channel: FeatureShortcutChannel, in host: AppStore) -> FeatureShortcutGesture? {
        owners[command.action]?.shortcutGesture(for: command, channel: channel, in: host)
    }

    package func includesShortcut(_ command: AppCommand) -> Bool {
        owners[command.action]?.includesShortcut(command) ?? true
    }

    package func shortcutRegistration(for command: AppCommand, key: HotKey) -> FeatureShortcutRegistration {
        owners[command.action]?.shortcutRegistration(for: command, key: key) ?? .exclusive
    }

    package func permitsShortcut(_ command: AppCommand) -> Bool {
        owners[command.action]?.permitsShortcut(command) ?? true
    }

    package func reservesShortcut(_ key: HotKey) -> Bool {
        modules.contains { $0.reservesShortcut(key) }
    }

    package func ignoresShortcutEvent(_ event: CGEvent) -> Bool {
        modules.contains { $0.ignoresShortcutEvent(event) }
    }

    package func receive(_ event: FeatureRuntimeEvent, in host: AppStore) {
        for module in modules { module.receive(event, in: host) }
    }

    package func didSetEnabled(_ featureID: FeatureID, enabled: Bool, in host: AppStore) {
        byFeature[featureID]?.didSetEnabled(enabled, in: host)
    }

    package func prepareForQuit() async -> Bool {
        var ready = true
        for module in modules {
            if !(await module.prepareForQuit()) { ready = false }
        }
        return ready
    }
}
