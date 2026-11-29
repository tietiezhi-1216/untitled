import AppKit
import Combine
import CryptoKit
import Foundation
import Security
import UntitledPluginSDK

struct XiaomiHistoryClient: Codable, Identifiable {
    let id: UUID
    let name: String
    let digest: String
}

@MainActor final class WirelessMicrophoneAgentAccess: ObservableObject {
    @Published private(set) var clients: [XiaomiHistoryClient] = []
    private var file: URL?
    private var pluginID = ""

    func configure(directory: URL, pluginID: String) {
        self.pluginID = pluginID
        file = directory.appendingPathComponent("clients.json")
        if let file, let data = try? Data(contentsOf: file), let rows = try? JSONDecoder().decode([XiaomiHistoryClient].self, from: data) {
            clients = rows
        }
    }

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.untitled.app.wireless-history." + pluginID,
         kSecAttrAccount as String: id.uuidString]
    }

    private func save(_ rows: [XiaomiHistoryClient]) throws {
        guard let file else { throw PluginError.invalid("回眸目录尚未就绪。") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(rows).write(to: file, options: .atomic)
        clients = rows
    }

    func create(_ name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, clients.count < 16 else { throw PluginError.invalid("请输入客户端名称，最多可创建 16 个授权。") }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw PluginError.invalid("无法生成授权密钥。") }
        let token = Data(bytes).base64EncodedString()
        let client = XiaomiHistoryClient(id: UUID(), name: name, digest: Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString())
        var item = query(client.id)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw PluginError.invalid("无法在钥匙串保存客户端密钥。") }
        do { try save(clients + [client]) } catch { SecItemDelete(query(client.id) as CFDictionary); throw error }
    }

    func revoke(_ id: UUID) throws {
        try save(clients.filter { $0.id != id })
        SecItemDelete(query(id) as CFDictionary)
    }

    func revokeAll() throws {
        guard !clients.isEmpty else { return }
        let old = clients
        try save([])
        for client in old { SecItemDelete(query(client.id) as CFDictionary) }
    }

    func configuration(_ client: XiaomiHistoryClient, toml: Bool) throws -> String {
        guard clients.contains(where: { $0.id == client.id }) else { throw PluginError.invalid("该授权已经撤销。") }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/UntitledWirelessHistory")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw PluginError.invalid("找不到随 Untitled 签名的回眸组件。") }
        var query = query(client.id)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else { throw PluginError.invalid("无法读取钥匙串中的授权。") }
        let args = [pluginID, client.id.uuidString]
        if toml {
            func quoted(_ text: String) throws -> String {
                String(decoding: try JSONEncoder().encode(text), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            }
            return """
            [mcp_servers.untitled_wireless_history]
            command = \(try quoted(helper.path))
            args = [\(try quoted(args[0])), \(try quoted(args[1]))]
            [mcp_servers.untitled_wireless_history.env]
            UNTITLED_HISTORY_TOKEN = \(try quoted(token))
            """
        }
        let value: [String: Any] = ["mcpServers": ["untitled-wireless-history": [
            "command": helper.path, "args": args, "env": ["UNTITLED_HISTORY_TOKEN": token]]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]), as: UTF8.self)
    }
}
