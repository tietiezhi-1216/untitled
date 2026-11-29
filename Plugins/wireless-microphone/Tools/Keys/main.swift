import Darwin
import Foundation
import IOKit
import IOKit.hidsystem

private typealias Row = RemoteKeyRules.Row
private enum Failure: Error { case invalid, busy, property }

/// Resolve a logical HID event service only when it descends from the exact raw
/// Bluetooth keyboard selected by the host. No other keyboard is modified.
private func matches(_ service: IOHIDServiceClient, rawID: UInt64) -> Bool {
    func property(_ key: String) -> Any? { IOHIDServiceClientCopyProperty(service, key as CFString) }
    guard property(kIOHIDVendorIDKey) as? Int == 0x2717, property(kIOHIDProductIDKey) as? Int == 0x32b8,
          property(kIOHIDPrimaryUsagePageKey) as? Int == 1, property(kIOHIDPrimaryUsageKey) as? Int == 6,
          (property(kIOHIDTransportKey) as? String)?.lowercased().hasPrefix("bluetooth") == true,
          let logicalID = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { return false }
    var entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(logicalID.uint64Value))
    defer { if entry != 0 { IOObjectRelease(entry) } }
    for _ in 0..<16 where entry != 0 {
        var id: UInt64 = 0
        if IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS && id == rawID { return true }
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return false }
        IOObjectRelease(entry)
        entry = parent
    }
    return false
}

private func run() throws {
    let args = CommandLine.arguments.dropFirst()
    guard (2...33).contains(args.count), let first = args.first, let rawID = UInt64(first), rawID != 0 else { throw Failure.invalid }
    let keys = args.dropFirst().compactMap(UInt8.init)
    guard keys.count == args.count - 1, Set(keys).count == keys.count, !keys.contains(0) else { throw Failure.invalid }
    let usages = keys.map { (UInt64(7) << 32) | UInt64($0) }
    let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
    let matched = services.filter { matches($0, rawID: rawID) }
    guard matched.count == 1, let service = matched.first else { throw Failure.invalid }

    let key = "UserKeyMapping" as CFString
    func readRules() throws -> [Row] {
        guard let value = IOHIDServiceClientCopyProperty(service, key) else { return [] }
        guard let rows = value as? [Row], rows.count <= 512,
              rows.allSatisfy({ $0[RemoteKeyRules.src] != nil && $0[RemoteKeyRules.dst] != nil }) else { throw Failure.property }
        return rows
    }
    func writeRules(_ rows: [Row]) throws {
        guard IOHIDServiceClientSetProperty(service, key, rows as CFArray), try readRules() == rows else { throw Failure.property }
    }
    var bootBytes = [CChar](repeating: 0, count: 64), size = bootBytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bootBytes, &size, nil, 0) == 0,
          let boot = UUID(uuidString: String(cString: bootBytes)) else { throw Failure.invalid }
    // A boot-specific service identity prevents a checkpoint from an older boot
    // being applied to a different device which received the same registry ID.
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("com.untitled.wireless-keys-\(boot.uuidString)-\(rawID)")
    let lock = open(base.appendingPathExtension("lock").path, O_CREAT | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw Failure.busy }
    defer { close(lock) }
    var acquired = false
    for _ in 0..<25 {
        if flock(lock, LOCK_EX | LOCK_NB) == 0 { acquired = true; break }
        guard errno == EWOULDBLOCK else { throw Failure.busy }
        usleep(20_000)
    }
    guard acquired else { throw Failure.busy }
    let checkpoint = base.appendingPathExtension("json")
    func restore(_ plan: RemoteKeyRules) throws {
        let current = try readRules(), next = plan.restored(current)
        if next != current { try writeRules(next) }
        try FileManager.default.removeItem(at: checkpoint)
    }
    if FileManager.default.fileExists(atPath: checkpoint.path) {
        guard (try checkpoint.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 128_000 else { throw Failure.invalid }
        let pending = try JSONDecoder().decode(RemoteKeyRules.self, from: Data(contentsOf: checkpoint))
        guard pending.boot == boot.uuidString, pending.usages.count <= 32 else { throw Failure.invalid }
        try restore(pending)
    }
    let current = try readRules()
    let plan = RemoteKeyRules(boot: boot.uuidString, usages: usages, current: current)
    try JSONEncoder().encode(plan).write(to: checkpoint, options: .atomic)
    defer { try? restore(plan) }
    try writeRules(plan.masked(current))
    try FileHandle.standardOutput.write(contentsOf: Data("ready\n".utf8))
    var byte: UInt8 = 0
    while true {
        let size = read(STDIN_FILENO, &byte, 1)
        if size == 0 || (size < 0 && errno != EINTR) { break }
    }
}

signal(SIGPIPE, SIG_IGN)
signal(SIGTERM) { _ in _ = close(STDIN_FILENO) }
signal(SIGHUP) { _ in _ = close(STDIN_FILENO) }
do { try run() } catch { exit(1) }
