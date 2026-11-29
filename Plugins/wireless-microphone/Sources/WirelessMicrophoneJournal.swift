import AppKit
import ApplicationServices
import Combine
import Foundation
import UntitledPluginSDK

struct XiaomiUsageDay: Codable {
    var keys: [String: Int] = [:]
    var actions: [String: Int]?
    var seconds = 0.0
    var sessions = 0
    var longest: [Double] = []
    mutating func add(_ other: Self) {
        keys.merge(other.keys, uniquingKeysWith: +)
        if let otherActions = other.actions { actions = (actions ?? [:]).merging(otherActions, uniquingKeysWith: +) }
        seconds += other.seconds
        sessions += other.sessions
        longest = Array((longest + other.longest).sorted(by: >).prefix(10))
    }
}

struct XiaomiUtterance: Codable, Identifiable {
    let id: UUID
    let date: Date
    let application: String
    let text: String
    var startedAt: Date?
    var bundleIdentifier: String?
    var timeZoneIdentifier: String?
    var source: String?
}

@MainActor final class WirelessMicrophoneJournal: ObservableObject {
    @Published private(set) var days: [String: XiaomiUsageDay] = [:]
    @Published private(set) var history: [XiaomiUtterance] = []
    @Published private(set) var keepsHistory = false
    @Published private(set) var issue: String?

    private(set) var directory: URL?
    private var archive: URL? { directory?.appendingPathComponent("revisit.json") }
    private var calendar = Calendar.autoupdatingCurrent
    private var pendingWrite: Task<Void, Never>?
    private let capture = XiaomiDictationCapture()

    func configure(_ url: URL) {
        directory = url
        do {
            days = try load([String: XiaomiUsageDay].self, "usage.json") ?? [:]
            history = try load([XiaomiUtterance].self, "revisit.json") ?? []
            keepsHistory = try load(Bool.self, "record-enabled.json") ?? false
        } catch { issue = "无法读取无线麦的本机记录。" }
    }

    private func load<T: Decodable>(_ type: T.Type, _ file: String) throws -> T? {
        guard let url = directory?.appendingPathComponent(file), FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 10_000_000 else {
            throw PluginError.invalid("记录文件超过大小限制。")
        }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func write<T: Encodable>(_ value: T, _ file: String) throws {
        guard let directory else { throw PluginError.invalid("记录目录尚未就绪。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(file)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year,.month,.day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func usage(days span: Int?, now: Date = Date()) -> XiaomiUsageDay {
        let start = span.flatMap { calendar.date(byAdding: .day, value: 1 - $0, to: now) }.map(key)
        let today = key(now)
        return days.reduce(into: .init()) { result, pair in
            if start.map({ ($0...today).contains(pair.key) }) ?? true { result.add(pair.value) }
        }
    }

    func usage(on date: Date) -> XiaomiUsageDay { days[key(date)] ?? .init() }

    func keyDown(_ button: XiaomiRemoteButton, now: Date = Date()) {
        guard directory != nil else { return }
        days[key(now), default: .init()].keys[button.rawValue, default: 0] += 1
        scheduleWrite()
    }

    func action(_ action: XiaomiButtonAction, now: Date = Date()) {
        guard directory != nil else { return }
        var entry = XiaomiUsageDay()
        entry.actions = [action.rawValue: 1]
        days[key(now), default: .init()].add(entry)
        scheduleWrite()
    }

    func voiceFinished(seconds: Double, now: Date = Date()) {
        guard directory != nil, seconds > 0 else { return }
        var item = XiaomiUsageDay()
        item.sessions = 1
        item.seconds = seconds
        item.longest = [seconds]
        days[key(now), default: .init()].add(item)
        scheduleWrite()
    }

    private func scheduleWrite() {
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            self?.flush()
        }
    }

    private func flush() {
        guard pendingWrite != nil else { return }
        pendingWrite?.cancel()
        pendingWrite = nil
        if days.count > 3662, let oldest = days.keys.filter({ $0 != "earlier" }).min(),
           let day = days.removeValue(forKey: oldest) { days["earlier", default: .init()].add(day) }
        do { try write(days, "usage.json") } catch { issue = "无法保存使用统计。" }
    }

    func setRecording(_ enable: Bool) throws {
        try write(enable, "record-enabled.json")
        keepsHistory = enable
        if !enable { capture.cancel() }
    }

    func startCapture(source: String, allowed: @escaping () -> Bool) {
        guard keepsHistory, allowed() else { return }
        capture.arm(source: source, allowed: allowed)
    }

    func finishCapture(hasAudio: Bool) {
        guard keepsHistory, hasAudio else { capture.cancel(); return }
        capture.finish { [weak self] entry in
            guard let self, self.keepsHistory else { return }
            do {
                let next = [entry] + Array(self.history.prefix(499))
                try self.write(next, "revisit.json")
                self.history = next
            } catch { self.issue = "无法保存本条回眸。" }
        }
    }

    func delete(_ ids: Set<UUID>) throws {
        let next = history.filter { !ids.contains($0.id) }
        try write(next, "revisit.json")
        history = next
    }

    func stop() { capture.cancel(); flush() }
}

/// Read only the inserted range of the same ordinary text control after a real voice session.
/// Count/range invariants reject text replacements, cursor movement and nonconforming AX clients.
@MainActor private final class XiaomiDictationCapture {
    struct Anchor {
        let process: NSRunningApplication
        let began: Date
        let source: String
        let element: AXUIElement
        let offset: CFIndex
        let replaced: CFIndex
        let count: Int
        let keyDowns: UInt32
        let clicks: UInt32
    }
    private var anchor: Anchor?
    private var allowed: (() -> Bool)?
    private var settle: Task<Void, Never>?

    func arm(source: String, allowed: @escaping () -> Bool) {
        cancel()
        guard allowed(), let app = XiaomiApplicationAccess.front, app != .current,
              let node = XiaomiApplicationAccess.focused(app), XiaomiApplicationAccess.editable(node),
              let range = selection(node), let count = count(node), range.location >= 0, range.length >= 0,
              range.location + range.length <= count else { return }
        anchor = Anchor(process: app, began: .now, source: source, element: node, offset: range.location, replaced: range.length, count: count,
                        keyDowns: CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown),
                        clicks: CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown))
        self.allowed = allowed
    }

    func finish(onFinal: @escaping (XiaomiUtterance) -> Void) {
        guard let anchor, let allowed else { return }
        self.anchor = nil
        let endedAt = Date()
        settle?.cancel()
        settle = Task { [weak self] in
            var last: String?, stable = 0
            for _ in 0..<16 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, allowed(), anchor.process.isActive,
                      CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) == anchor.keyDowns,
                      CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == anchor.clicks,
                      let node = XiaomiApplicationAccess.focused(anchor.process), CFEqual(node, anchor.element),
                      XiaomiApplicationAccess.editable(node),
                      let range = self.selection(node), range.length == 0, let count = self.count(node) else { return }
                let added = count - anchor.count + anchor.replaced
                guard (1...1024).contains(added), range.location == anchor.offset + added else { last = nil; stable = 0; continue }
                var requested = CFRange(location: anchor.offset, length: added)
                var result: CFTypeRef?
                guard let value = AXValueCreate(.cfRange, &requested),
                      AXUIElementCopyParameterizedAttributeValue(node, kAXStringForRangeParameterizedAttribute as CFString, value, &result) == .success,
                      let text = result as? String, text.utf16.count == added else { return }
                if last == text { stable += 1 } else { stable = 0; last = text }
                if stable >= 2 {
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onFinal(XiaomiUtterance(id: UUID(), date: endedAt, application: anchor.process.localizedName ?? "应用",
                                               text: text, startedAt: anchor.began, bundleIdentifier: anchor.process.bundleIdentifier,
                                               timeZoneIdentifier: TimeZone.current.identifier, source: anchor.source))
                    }
                    return
                }
            }
        }
    }

    private func selection(_ node: AXUIElement) -> CFRange? {
        guard let raw = XiaomiApplicationAccess.attribute(node, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(raw as! AXValue, .cfRange, &range) ? range : nil
    }

    private func count(_ node: AXUIElement) -> Int? {
        XiaomiApplicationAccess.attribute(node, kAXNumberOfCharactersAttribute) as? Int
    }

    func cancel() { settle?.cancel(); settle = nil; anchor = nil; allowed = nil }
}
