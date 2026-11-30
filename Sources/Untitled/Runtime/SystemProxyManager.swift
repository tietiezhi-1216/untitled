import AppKit
import Foundation
import Security
import SystemConfiguration
import UntitledPluginSDK

/// Only the host can acquire OS authorization or write macOS network preferences.
@MainActor final class SystemProxyAuthorization {
    static let shared = SystemProxyAuthorization()
    private var reference: AuthorizationRef?

    private static nonisolated func copyRight(_ reference: AuthorizationRef, interactive: Bool) -> Bool {
        "system.services.systemconfiguration.network".withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                let flags: AuthorizationFlags = interactive ? [.extendRights, .interactionAllowed] : [.extendRights]
                return AuthorizationCopyRights(reference, &rights, nil, flags, nil) == errAuthorizationSuccess
            }
        }
    }

    private static nonisolated func makeReference() -> AuthorizationRef? {
        var reference: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &reference) == errAuthorizationSuccess else { return nil }
        return reference
    }

    var status: HostPermissionStatus {
        if let reference, Self.copyRight(reference, interactive: false) { return .authorized }
        return .notGranted
    }

    func request() async {
        let address = await Task.detached { () -> UInt? in
            guard let reference = Self.makeReference() else { return nil }
            guard Self.copyRight(reference, interactive: true) else {
                AuthorizationFree(reference, [])
                return nil
            }
            // Transfer sole ownership of this C handle to the main actor.
            return UInt(bitPattern: reference)
        }.value
        guard let address, let granted = AuthorizationRef(bitPattern: address) else { return }
        if let reference { AuthorizationFree(reference, []) }
        reference = granted
    }

    func authorizedReference() throws -> AuthorizationRef {
        if reference == nil { reference = Self.makeReference() }
        guard let reference, Self.copyRight(reference, interactive: false) else {
            throw PluginError.invalid("未获准修改系统代理。请在 Untitled「设置 → 权限管理」授权后重试；也可以在 macOS「网络 → 代理」中手动恢复。")
        }
        return reference
    }

    var driver: HostPermissionDriver {
        .init(descriptor: .init(id: .systemProxy, title: "系统代理", summary: "允许主动替换并恢复 macOS 网络代理设置。", symbol: "network"),
              status: { self.status }, request: { await self.request() }, openSettings: {
                  NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension")!)
              })
    }
}

/// A write-ahead backup of just the fields we own, not the whole network configuration.
@MainActor package final class SystemProxyManager {
    package typealias Configurations = [String: [String: Any]]
    package typealias Transform = (Configurations) throws -> Configurations
    package typealias Edit = (_ currentLocationOnly: Bool, _ transform: Transform) throws -> Void

    private struct Journal: Codable {
        let owner: String
        let port: UInt16
        let originals: [String: Data]
    }

    private static let protocols = ["HTTP", "HTTPS", "SOCKS"]
    private static let groups = protocols.map { [$0 + "Enable", $0 + "Proxy", $0 + "Port"] }
        + [["ProxyAutoConfigEnable", "ProxyAutoConfigURLString", "ProxyAutoConfigJavaScript"], ["ProxyAutoDiscoveryEnable"]]
    private static let keys = Set(groups.flatMap { $0 })
    private let url: URL
    private let edit: Edit

    package init(journalURL: URL, edit: @escaping Edit) {
        url = journalURL
        self.edit = edit
    }

    convenience init(journalURL: URL) {
        self.init(journalURL: journalURL, edit: Self.editNetworkPreferences)
    }

    package func isPending(for owner: String) -> Bool { (try? load()?.owner) == owner }

    package func apply(owner: String, port: UInt16) throws {
        guard try load() == nil else {
            throw PluginError.invalid("已有系统代理替换记录。请先停止占用它的插件，或恢复原系统代理。")
        }
        let replacement = Self.replacement(port)
        try edit(true) { settings in
            guard !settings.isEmpty else { throw PluginError.invalid("当前网络位置没有可修改代理的网络服务。") }
            let changed = settings.mapValues { $0.merging(replacement) { _, new in new } }
            var originals: [String: Data] = [:]
            for (id, settings) in settings {
                let original = settings.filter { Self.keys.contains($0.key) }
                let expected = original.merging(replacement) { _, new in new }
                if !NSDictionary(dictionary: original).isEqual(to: expected) {
                    originals[id] = try PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0)
                }
            }
            guard !originals.isEmpty else { return [:] }
            try save(Journal(owner: owner, port: port, originals: originals))
            return changed
        }
    }

    /// Cleanup is owned by the journaled plugin, including when it has been disabled.
    /// A nil owner is reserved for host recovery after an abnormal exit.
    package func restore(owner: String?) throws {
        guard let journal = try load(), owner == nil || journal.owner == owner else { return }
        let replacement = Self.replacement(journal.port)
        try edit(false) { current in
            var changes: Configurations = [:]
            for (id, data) in journal.originals {
                guard var settings = current[id] else { continue }
                guard let original = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw Self.invalidJournal
                }
                var changed = false
                for group in Self.groups {
                    let before = original.filter { group.contains($0.key) }
                    let expected = before.merging(replacement.filter { group.contains($0.key) }) { _, new in new }
                    let actual = settings.filter { group.contains($0.key) }
                    // A later edit by the user or another program wins for that protocol.
                    guard NSDictionary(dictionary: expected).isEqual(to: actual),
                          !NSDictionary(dictionary: before).isEqual(to: actual) else { continue }
                    for key in group { settings[key] = before[key] }
                    changed = true
                }
                if changed { changes[id] = settings }
            }
            return changes
        }
        try FileManager.default.removeItem(at: url)
    }

    private static func replacement(_ port: UInt16) -> [String: Any] {
        var settings: [String: Any] = ["ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        for name in protocols {
            settings[name + "Enable"] = 1
            settings[name + "Proxy"] = "127.0.0.1"
            settings[name + "Port"] = Int(port)
        }
        return settings
    }

    private static var invalidJournal: PluginError {
        .invalid("系统代理恢复记录不可读。请在 macOS「网络 → 代理」中检查并恢复设置。")
    }
    private func load() throws -> Journal? {
        do { return try PropertyListDecoder().decode(Journal.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { throw Self.invalidJournal }
    }
    private func save(_ journal: Journal) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The original PAC URL may contain private data. Restrict access before publishing the file.
        let staging = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw PluginError.invalid("无法保存原系统代理，不会替换当前设置。")
        }
        defer { try? FileManager.default.removeItem(at: staging) }
        try PropertyListEncoder().encode(journal).write(to: staging)
        try FileManager.default.moveItem(at: staging, to: url)
    }

    private static func editNetworkPreferences(currentLocationOnly: Bool, transform: Transform) throws {
        let authorization = try SystemProxyAuthorization.shared.authorizedReference()
        guard let preferences = SCPreferencesCreateWithAuthorization(nil, HostInfo.name as CFString, nil, authorization),
              SCPreferencesLock(preferences, false) else { throw networkError() }
        defer { SCPreferencesUnlock(preferences) }
        let services: [SCNetworkService]
        if currentLocationOnly {
            guard let location = SCNetworkSetCopyCurrent(preferences),
                  let current = SCNetworkSetCopyServices(location) as? [SCNetworkService] else { throw networkError() }
            services = current.filter { SCNetworkServiceGetEnabled($0) }
        } else {
            guard let all = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else { throw networkError() }
            services = all
        }
        var configurations: Configurations = [:]
        var proxies: [String: SCNetworkProtocol] = [:]
        for service in services {
            guard let id = SCNetworkServiceGetServiceID(service) as String?,
                  let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                  !currentLocationOnly || SCNetworkProtocolGetEnabled(proxy) else { continue }
            proxies[id] = proxy
            configurations[id] = SCNetworkProtocolGetConfiguration(proxy) as? [String: Any] ?? [:]
        }
        let changes = try transform(configurations)
        for (id, configuration) in changes {
            guard let proxy = proxies[id], SCNetworkProtocolSetConfiguration(proxy, configuration as CFDictionary) else {
                throw networkError()
            }
        }
        if !changes.isEmpty, !SCPreferencesCommitChanges(preferences) { throw networkError() }
        if (!changes.isEmpty || !currentLocationOnly), !SCPreferencesApplyChanges(preferences) { throw networkError() }
    }

    private static func networkError() -> PluginError {
        .invalid("macOS 未能写入网络代理（\(SCError())）。请退出正在修改网络的应用，并检查 Untitled 的「系统代理」权限后重试。")
    }
}

@MainActor package struct PluginSystemProxyClient {
    package let apply: (UInt16) throws -> Void
    package let restore: () throws -> Void
    package let isPending: () -> Bool
    package let requestRecoveryAuthorization: () async -> Void
}
