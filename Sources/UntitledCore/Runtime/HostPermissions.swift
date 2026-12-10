import Combine
import Foundation

package enum HostPermissionStatus: Equatable {
    case authorized, notDetermined, notGranted, denied, restricted, unknown

    package var title: String {
        switch self {
        case .authorized: "已授权"
        case .notDetermined: "尚未请求"
        case .notGranted: "未授权"
        case .denied: "已拒绝"
        case .restricted: "受系统限制"
        case .unknown: "状态未知"
        }
    }
}

package struct HostPermissionDescriptor: Identifiable {
    package let id: HostPermissionID
    package let title: String
    package let summary: String
    package let symbol: String
}

@MainActor package struct HostPermissionDriver {
    package let descriptor: HostPermissionDescriptor
    package let status: () -> HostPermissionStatus
    package let request: () async -> Void
    package let openSettings: () -> Void
    package var asyncStatus: (() async -> HostPermissionStatus)? = nil

    package init(
        descriptor: HostPermissionDescriptor,
        status: @escaping () -> HostPermissionStatus,
        request: @escaping () async -> Void,
        openSettings: @escaping () -> Void,
        asyncStatus: (() async -> HostPermissionStatus)? = nil
    ) {
        self.descriptor = descriptor
        self.status = status
        self.request = request
        self.openSettings = openSettings
        self.asyncStatus = asyncStatus
    }
}

package enum HostSettingsPage: String, CaseIterable { case general, softwareUpdate, permissions }

package struct HostPermissionRequest: Identifiable, Equatable {
    package enum Source: Equatable { case feature(FeatureID), hostShortcutRouting }
    package let source: Source
    package let permissions: Set<HostPermissionID>

    package var featureID: FeatureID? {
        if case .feature(let id) = source { return id }
        return nil
    }

    package var name: String {
        switch source {
        case .feature(let feature): feature.title
        case .hostShortcutRouting: "全局快捷键"
        }
    }

    package var id: String { featureID?.rawValue ?? "host.shortcutRouting" }

    package init(feature: FeatureID, permissions: Set<HostPermissionID>) {
        self.source = .feature(feature)
        self.permissions = permissions
    }

    package init(hostShortcutRouting permissions: Set<HostPermissionID>) {
        self.source = .hostShortcutRouting
        self.permissions = permissions
    }
}

package enum HostPermissionError: LocalizedError {
    case missing
    package var errorDescription: String? { "请在「系统权限」中完成授权后重试。" }
}

/// Centralized broker for all macOS OS permission checks, prompts, and Settings deep links.
@MainActor package final class HostPermissionCenter: ObservableObject {
    package let drivers: [HostPermissionDriver]
    private let byID: [HostPermissionID: HostPermissionDriver]
    private var statusQueries: [HostPermissionID: UUID] = [:]

    @Published package private(set) var statuses: [HostPermissionID: HostPermissionStatus] = [:]
    @Published package private(set) var requesting: HostPermissionID?
    @Published package private(set) var messages: [HostPermissionID: String] = [:]
    @Published package var pendingRequest: HostPermissionRequest?
    @Published package var settingsPage: HostSettingsPage = .general
    package var presentManagement: () -> Void = {}

    package init(drivers: [HostPermissionDriver]) {
        precondition(Set(drivers.map { $0.descriptor.id }).count == drivers.count)
        self.drivers = drivers
        self.byID = Dictionary(uniqueKeysWithValues: drivers.map { ($0.descriptor.id, $0) })
        refresh()
    }

    package func status(_ id: HostPermissionID) -> HostPermissionStatus { statuses[id] ?? .unknown }

    package var authorizedCount: Int {
        drivers.filter { status($0.descriptor.id) == .authorized }.count
    }

    package func refresh(_ ids: Set<HostPermissionID>? = nil) {
        var next = statuses
        for driver in drivers where driver.asyncStatus == nil && (ids?.contains(driver.descriptor.id) ?? true) {
            next[driver.descriptor.id] = driver.status()
        }
        if next != statuses { statuses = next }
    }

    package func refreshForDisplay(_ ids: Set<HostPermissionID>? = nil) async {
        refresh(ids)
        for driver in drivers where driver.asyncStatus != nil && (ids?.contains(driver.descriptor.id) ?? true) {
            _ = await systemStatus(driver.descriptor.id)
        }
    }

    package func systemStatus(_ id: HostPermissionID) async -> HostPermissionStatus {
        guard let query = byID[id]?.asyncStatus else {
            refresh([id])
            return status(id)
        }
        let token = UUID()
        statusQueries[id] = token
        let result = await query()
        if statusQueries[id] == token {
            statusQueries[id] = nil
            if statuses[id] != result { statuses[id] = result }
        }
        return result
    }

    package func reveal() {
        settingsPage = .permissions
        refresh()
        presentManagement()
    }

    package func require(_ ids: Set<HostPermissionID>, for feature: FeatureID, isEnabled: Bool) throws {
        guard isEnabled else { throw PluginError.invalid("\(feature.title)已停用。") }
        guard ids.allSatisfy({ byID[$0] != nil }) else {
            throw PluginError.invalid("请求了不支持的系统权限。")
        }
        guard ids.allSatisfy({ byID[$0]?.asyncStatus == nil }) else {
            throw PluginError.invalid("此权限需要异步检查。")
        }
        guard !ids.isEmpty else { return }
        refresh(ids)
        let missing = ids.filter { status($0) != .authorized }
        guard !missing.isEmpty else { return }
        pendingRequest = .init(feature: feature, permissions: missing)
        reveal()
        throw HostPermissionError.missing
    }

    package func isAuthorized(_ id: HostPermissionID, for feature: FeatureID, isEnabled: Bool) -> Bool {
        isEnabled && byID[id]?.asyncStatus == nil && byID[id]?.status() == .authorized
    }

    package func request(_ id: HostPermissionID) async {
        guard requesting == nil, let driver = byID[id] else { return }
        requesting = id
        defer { requesting = nil }
        let before = await systemStatus(id)
        guard before == .notGranted || before == .notDetermined else { return }
        await driver.request()
        let after = await systemStatus(id)
        messages[id] = after == .authorized ? nil : "请在系统设置中允许 \(HostInfo.name)；部分权限更改后需要重新启动应用。"
    }

    package func openSettings(_ id: HostPermissionID) { byID[id]?.openSettings() }

    package static let shortcutRoutingPermissions: Set<HostPermissionID> = [.accessibility]

    package func hasShortcutRoutingAccess() -> Bool {
        Self.shortcutRoutingPermissions.allSatisfy { byID[$0]?.status() == .authorized }
    }

    package func revealShortcutRoutingPermissions() {
        refresh(Self.shortcutRoutingPermissions)
        pendingRequest = .init(hostShortcutRouting: Self.shortcutRoutingPermissions)
        reveal()
    }
}
