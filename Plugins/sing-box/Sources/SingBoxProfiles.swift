import Foundation
import UntitledHost
import UntitledPluginSDK

package enum SingBoxConfiguration {
    package static let port: UInt16 = 18178
    static let maximumBytes = 256 * 1024

    package static func prepare(_ data: Data) throws -> Data {
        guard (1...maximumBytes).contains(data.count),
              var config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let outbounds = config["outbounds"] as? [[String: Any]], !outbounds.isEmpty else {
            throw PluginError.invalid("请粘贴不超过 256 KiB、包含 outbounds 的完整 sing-box JSON 配置。")
        }
        let endpoints = config["endpoints"] as? [[String: Any]] ?? []
        func usesSystemInterface(_ item: [String: Any]) -> Bool {
            item["system"] as? Bool == true || item["system_interface"] as? Bool == true
        }
        if outbounds.contains(where: { $0["type"] as? String == "tailscale" || ($0["type"] as? String == "wireguard" && usesSystemInterface($0)) }) ||
            endpoints.contains(where: { $0["type"] as? String != "wireguard" || usesSystemInterface($0) }) {
            throw PluginError.invalid("首版不支持需要额外网络接口的端点（例如 Tailscale 或系统 WireGuard）。")
        }
        let imported = config["inbounds"] as? [[String: Any]] ?? []
        let inbound = imported.first { $0["type"] as? String == "mixed" } ?? imported.first { item in
            ["http", "socks", "tun"].contains(item["type"] as? String ?? "")
        }
        // Rebuild rather than editing user listener fields (authentication, TLS, reuse, TUN, etc.).
        config["inbounds"] = [["type": "mixed", "tag": inbound?["tag"] as? String ?? "untitled-mixed",
                               "listen": "127.0.0.1", "listen_port": Int(port), "set_system_proxy": false]]
        config["services"] = nil
        config["experimental"] = nil
        config["log"] = ["disabled": true]
        return try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .fragmentsAllowed])
    }
}

package struct SingBoxProfile: Identifiable, Codable, Equatable {
    package let id: UUID
    package var name: String
}

@MainActor package final class SingBoxProfiles {
    package struct Secrets {
        let read: (UUID) throws -> Data?
        let save: (UUID, Data) throws -> Void
        let delete: (UUID) throws -> Void

        package init(read: @escaping (UUID) throws -> Data?, save: @escaping (UUID, Data) throws -> Void,
                     delete: @escaping (UUID) throws -> Void) {
            self.read = read; self.save = save; self.delete = delete
        }

        init(pluginID: String) {
            let service = "\(pluginID).profiles"
            self.init(read: { try AppCredentials.read(service: service, account: $0.uuidString) },
                      save: { try AppCredentials.save($1, service: service, account: $0.uuidString) },
                      delete: { try AppCredentials.delete(service: service, account: $0.uuidString) })
        }
    }

    private struct Metadata: Codable {
        var profiles: [SingBoxProfile] = []
        var selected: UUID?
        var useSystemProxy = false
        var nodeChoices: [String: [String: String]]? // Optional for existing profile libraries.
    }

    package static let limit = 24
    private let url: URL
    private let secrets: Secrets
    private var metadata: Metadata
    package var profiles: [SingBoxProfile] { metadata.profiles }
    package var selected: UUID? { metadata.selected }
    package var useSystemProxy: Bool { metadata.useSystemProxy }

    package init(url: URL, secrets: Secrets) throws {
        self.url = url; self.secrets = secrets
        do {
            let decoded = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: url))
            let ids = Set(decoded.profiles.map(\.id))
            guard decoded.profiles.count <= Self.limit, ids.count == decoded.profiles.count,
                  decoded.selected.map(ids.contains) ?? ids.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            metadata = decoded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            metadata = Metadata()
        } catch {
            throw PluginError.invalid("配置列表无法读取，原文件已保留。请检查插件数据后重试。")
        }
    }

    package func add(name: String, configuration: String) throws {
        guard profiles.count < Self.limit else { throw PluginError.invalid("最多保存 \(Self.limit) 套配置，请先删除不再使用的一套。") }
        let profile = SingBoxProfile(id: UUID(), name: try Self.validName(name))
        let raw = Data(configuration.utf8)
        _ = try SingBoxConfiguration.prepare(raw)
        try secrets.save(profile.id, raw)
        do {
            var next = metadata
            next.profiles.append(profile)
            if next.selected == nil { next.selected = profile.id }
            try commit(next)
        } catch {
            try secrets.delete(profile.id)
            throw error
        }
    }

    package func rename(_ id: UUID, name: String) throws {
        var next = metadata
        next.profiles[try index(of: id)].name = try Self.validName(name)
        try commit(next)
    }

    package func select(_ id: UUID) throws {
        _ = try index(of: id)
        guard selected != id else { return }
        var next = metadata; next.selected = id
        try commit(next)
    }

    package func setUseSystemProxy(_ use: Bool) throws {
        var next = metadata; next.useSystemProxy = use
        try commit(next)
    }

    package func delete(_ id: UUID) throws {
        var next = metadata
        next.profiles.remove(at: try index(of: id))
        next.nodeChoices?[id.uuidString] = nil
        if next.selected == id { next.selected = next.profiles.first?.id }
        let previous = metadata
        try commit(next)
        do { try secrets.delete(id) }
        catch {
            try commit(previous)
            throw error
        }
    }

    func nodeChoices(for id: UUID) -> [String: String] { metadata.nodeChoices?[id.uuidString] ?? [:] }

    func saveNode(_ tag: String, group: String, for id: UUID) throws {
        _ = try index(of: id)
        var next = metadata
        var choices = next.nodeChoices ?? [:]
        choices[id.uuidString, default: [:]][group] = tag
        next.nodeChoices = choices
        try commit(next)
    }

    package func configuration(for id: UUID) throws -> Data {
        _ = try index(of: id)
        guard let raw = try secrets.read(id) else {
            throw PluginError.invalid("钥匙串中没有这套配置，请重新粘贴并保存。")
        }
        return try SingBoxConfiguration.prepare(raw)
    }

    func removeAll() throws {
        for profile in profiles { try delete(profile.id) }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func index(of id: UUID) throws -> Int {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw PluginError.invalid("这套配置已不存在。") }
        return index
    }

    private static func validName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(trimmed.count), trimmed.utf8.count <= 320, !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw PluginError.invalid("请输入 1–80 字的单行配置名称。")
        }
        return trimmed
    }

    private func commit(_ next: Metadata) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            metadata = next
        } catch { throw PluginError.invalid("无法保存配置列表，请检查 Untitled 的应用支持目录后重试。") }
    }
}
