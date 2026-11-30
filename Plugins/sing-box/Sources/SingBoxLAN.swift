import Darwin
import Foundation
import Security
import SystemConfiguration
import UntitledPluginSDK

/// One numbered Ethernet/Wi-Fi interface and connected RFC 1918 IPv4 subnet.
/// Do not bind a wildcard address, VPN, or global-addressed interface.
struct SingBoxLANInterface: Hashable, Identifiable, Sendable {
    let device: String
    let ipv4: UInt32
    let prefix: Int

    var id: Self { self }
    var address: String { Self.format(ipv4) }
    var subnet: String { "\(Self.format(ipv4 & (UInt32.max << (32 - prefix))))/\(prefix)" }

    init?(device: String, address: UInt32, mask: UInt32) {
        let number = device.dropFirst(2)
        guard device.hasPrefix("en"), !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let privatePrefix: Int
        switch address {
        case 0x0A00_0000...0x0AFF_FFFF: privatePrefix = 8
        case 0xAC10_0000...0xAC1F_FFFF: privatePrefix = 12
        case 0xC0A8_0000...0xC0A8_FFFF: privatePrefix = 16
        default: return nil
        }
        let prefix = mask.nonzeroBitCount
        let host = address & ~mask
        guard (privatePrefix...30).contains(prefix), mask == UInt32.max << (32 - prefix),
              host != 0, host != ~mask else { return nil }
        self.device = device; self.ipv4 = address; self.prefix = prefix
    }

    static func current() -> [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var result = Set<Self>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            let required = UInt32(IFF_UP | IFF_RUNNING)
            guard item.ifa_flags & required == required,
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  Int(address.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size,
                  let mask = item.ifa_netmask else { continue }
            if let network = Self(device: String(cString: item.ifa_name), address: value(address), mask: value(mask)) {
                result.insert(network)
            }
        }
        return result.sorted { ($0.device, $0.ipv4) < ($1.device, $1.ipv4) }
    }

    private static func value(_ pointer: UnsafePointer<sockaddr>) -> UInt32 {
        // Darwin's netmask sockaddr can omit trailing zero octets (e.g. sa_len == 7 for /24).
        let offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr) ?? 4
        let count = min(4, max(0, Int(pointer.pointee.sa_len) - offset))
        guard count > 0 else { return 0 }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer).advanced(by: offset), count: count)
        return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } << (8 * (4 - count))
    }

    private static func format(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
    }
}

/// Credentials are only for the lifetime of an explicitly started session. They
/// are not persisted, put in process arguments, copied, or logged by the plugin.
struct SingBoxLANSession: Identifiable, Sendable {
    let id = UUID()
    let interface: SingBoxLANInterface
    let username = "untitled"
    let password: String

    init(interface: SingBoxLANInterface) throws {
        self.interface = interface
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else { throw PluginError.invalid("无法生成局域网共享密码。请关闭共享或重试。") }
        password = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    func addListener(to configuration: inout [String: Any]) throws {
        guard var listeners = configuration["inbounds"] as? [[String: Any]], listeners.count == 1,
              let localTag = listeners.first?["tag"] as? String, listeners.first?["listen"] as? String == "127.0.0.1" else {
            throw PluginError.invalid("无法为这套配置准备局域网监听。")
        }
        let tag = localTag == "untitled-lan" ? "untitled-lan-share" : "untitled-lan"
        listeners.append(["type": "mixed", "tag": tag, "listen": interface.address,
                          "listen_port": Int(SingBoxConfiguration.port), "set_system_proxy": false,
                          "users": [["username": username, "password": password]]])
        configuration["inbounds"] = listeners

        // Apply to the LAN path only, before the imported routes. Reuse existing
        // inbound-targeted DNS/routing behavior for the two equivalent listeners.
        var route = try Self.section("route", from: configuration)
        let existing = try Self.rules(from: route).map { Self.alias($0, local: localTag, lan: tag) }
        let denyOffSubnet: [String: Any] = ["type": "logical", "mode": "and", "action": "reject", "rules": [
            ["inbound": [tag]], ["source_ip_cidr": [interface.subnet], "invert": true],
        ]]
        route["rules"] = [denyOffSubnet] + existing
        configuration["route"] = route
        if configuration["dns"] != nil {
            var dns = try Self.section("dns", from: configuration)
            if dns["rules"] != nil { dns["rules"] = try Self.rules(from: dns).map { Self.alias($0, local: localTag, lan: tag) } }
            configuration["dns"] = dns
        }
    }

    private static func section(_ key: String, from configuration: [String: Any]) throws -> [String: Any] {
        guard let value = configuration[key] else { return [:] }
        guard let section = value as? [String: Any] else { throw PluginError.invalid("无法读取配置的 \(key) 规则。") }
        return section
    }

    private static func rules(from section: [String: Any]) throws -> [[String: Any]] {
        guard let value = section["rules"] else { return [] }
        guard let rules = value as? [[String: Any]] else { throw PluginError.invalid("无法读取配置中的规则列表。") }
        return rules
    }

    private static func alias(_ rule: [String: Any], local: String, lan: String) -> [String: Any] {
        var copy = rule
        if let tags = (rule["inbound"] as? String).map({ [$0] }) ?? (rule["inbound"] as? [String]),
           tags.contains(local), !tags.contains(lan) { copy["inbound"] = tags + [lan] }
        if let children = rule["rules"] as? [[String: Any]] {
            copy["rules"] = children.map { alias($0, local: local, lan: lan) }
        }
        return copy
    }
}

/// Watch just the chosen interface while sharing. No polling and no change to system settings.
final class SingBoxLANObserver {
    private final class Callback {
        let notify: @Sendable () -> Void
        init(_ notify: @escaping @Sendable () -> Void) { self.notify = notify }
    }
    private let store: SCDynamicStore

    init(device: String, changed: @escaping @Sendable () -> Void) throws {
        let keys = ["IPv4", "Link"].compactMap {
            SCDynamicStoreKeyCreateNetworkInterfaceEntity(nil, kSCDynamicStoreDomainState, device as CFString, $0 as CFString)
        }
        let callback = Callback(changed)
        // The dynamic store owns the callback context while a notification may still be queued.
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(), retain: { pointer in
            _ = Unmanaged<Callback>.fromOpaque(pointer).retain()
            return pointer
        }, release: { Unmanaged<Callback>.fromOpaque($0).release() }, copyDescription: nil)
        let subscription = withExtendedLifetime(callback) {
            SCDynamicStoreCreate(nil, "Untitled LAN proxy" as CFString, { _, _, pointer in
                if let pointer { Unmanaged<Callback>.fromOpaque(pointer).takeUnretainedValue().notify() }
            }, &context)
        }
        guard keys.count == 2, let store = subscription, SCDynamicStoreSetNotificationKeys(store, keys as CFArray, nil),
              SCDynamicStoreSetDispatchQueue(store, .main) else {
            throw PluginError.invalid("无法观察局域网接口变化。请关闭共享后重试。")
        }
        self.store = store
    }

    deinit { SCDynamicStoreSetDispatchQueue(store, nil) }
}
