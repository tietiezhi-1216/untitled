import Foundation
import Security

/// Injectable Security boundary: tests never read or modify the user's Keychain.
package struct CredentialBackend {
    var read: (_ service: String, _ account: String) -> (OSStatus, Data?)
    var update: (_ service: String, _ account: String, _ data: Data) -> OSStatus
    var add: (_ service: String, _ account: String, _ data: Data) -> OSStatus
    var delete: (_ service: String, _ account: String) -> OSStatus

    package static var system: Self {
        func query(_ service: String, _ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }
        return Self(read: { service, account in
            var request = query(service, account)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var value: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &value)
            return (status, value as? Data)
        }, update: { service, account, data in
            SecItemUpdate(query(service, account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }, add: { service, account, data in
            var request = query(service, account)
            request[kSecValueData as String] = data
            request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(request as CFDictionary, nil)
        }, delete: { service, account in SecItemDelete(query(service, account) as CFDictionary) })
    }
}

package enum AppCredentials {
    package static func read(service: String, account: String, backend: CredentialBackend = .system) throws -> Data? {
        let (status, value) = backend.read(service, account)
        if status == errSecSuccess {
            guard let value else { throw failure(status) }
            return value
        }
        if status == errSecItemNotFound { return nil }
        throw failure(status)
    }

    package static func save(_ data: Data, service: String, account: String, backend: CredentialBackend = .system) throws {
        let updated = backend.update(service, account, data)
        let status = updated == errSecItemNotFound ? backend.add(service, account, data) : updated
        guard status == errSecSuccess else { throw failure(status) }
    }

    package static func delete(service: String, account: String, backend: CredentialBackend = .system) throws {
        let status = backend.delete(service, account)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private static func failure(_ status: OSStatus) -> PluginError {
        .invalid("无法访问钥匙串（\(status)）。请在钥匙串访问中允许 Untitled，或重新输入密钥 / 重新配对。")
    }
}
