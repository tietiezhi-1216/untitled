import Foundation
import UntitledCore
import zlib

enum MusicPlatform: String, CaseIterable, Codable, Identifiable, Sendable {
    case wy, kw, kg, tx, mg

    var id: String { rawValue }

    var label: String {
        switch self {
        case .wy: "网易"
        case .kw: "酷我"
        case .kg: "酷狗"
        case .tx: "QQ"
        case .mg: "咪咕"
        }
    }

    static let fallbackPriority: [Self] = [.kw, .tx, .wy, .kg, .mg]

    static func displayName(for code: String?) -> String? {
        guard let code, let platform = Self(rawValue: code) else { return nil }
        return platform.label
    }
}

enum MusicPlaylistCategory: String, CaseIterable, Identifiable, Sendable {
    case recommended = "推荐"
    case chinese = "华语"
    case pop = "流行"
    case nostalgia = "怀旧"
    case light = "轻音乐"
    case western = "欧美"
    case rock = "摇滚"
    case rap = "说唱"
    case electronic = "电子"

    var id: String { rawValue }
    var title: String { rawValue }
}

enum MusicSearchScope: String, CaseIterable, Identifiable, Sendable {
    case all, wy, kw, kg, tx, mg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "聚合"
        case .wy: "网易"
        case .kw: "酷我"
        case .kg: "酷狗"
        case .tx: "QQ"
        case .mg: "咪咕"
        }
    }

    var platforms: [MusicPlatform] {
        switch self {
        case .all: MusicPlatform.allCases
        case .wy: [.wy]
        case .kw: [.kw]
        case .kg: [.kg]
        case .tx: [.tx]
        case .mg: [.mg]
        }
    }
}

enum MusicQuality: String, CaseIterable, Codable, Identifiable, Sendable {
    case q128k = "128k"
    case q320k = "320k"
    case flac = "flac"
    case flac24bit = "flac24bit"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .q128k: "标准 128k"
        case .q320k: "高品 320k"
        case .flac: "无损 FLAC"
        case .flac24bit: "母带 Hi-Res"
        }
    }

    /// Preferred quality followed by lower-bitrate fallbacks, matching LX Music's automatic downgrade.
    var fallbackOrder: [String] {
        switch self {
        case .flac24bit: ["flac24bit", "flac", "320k", "128k"]
        case .flac: ["flac", "320k", "128k"]
        case .q320k: ["320k", "128k"]
        case .q128k: ["128k"]
        }
    }

    static func candidates(preferred raw: String, supported: [String]) -> [String] {
        let preferred = Self(rawValue: raw) ?? .q320k
        let set = Set(supported)
        var ordered = preferred.fallbackOrder.filter { set.contains($0) }
        for item in ["128k", "320k", "flac", "flac24bit"] where set.contains(item) && !ordered.contains(item) {
            ordered.append(item)
        }
        return ordered
    }
}

struct MusicTrack: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let duration: Int
    var platform: String? = nil
    var musicInfo: Data? = nil
    var url: URL? = nil
    var catalogID: UUID? = nil
}

struct MusicPlaylist: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let tracks: [MusicTrack]
    var trackCount: Int? = nil
    var playCount: Int? = nil
    var subtitle: String? = nil
}

struct MusicPlaylistHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    var trackCount: Int? = nil
    var subtitle: String? = nil
    var openedAt: Date = Date()

    var asPlaylist: MusicPlaylist {
        MusicPlaylist(id: id, name: name, tracks: [], trackCount: trackCount, subtitle: subtitle)
    }
}

struct MusicCatalog: Sendable {
    static let maxBytes = 2 * 1024 * 1024
    let songs: [MusicTrack]
    let playlists: [MusicPlaylist]

    static func decode(_ data: Data, catalogID: UUID) throws -> Self {
        let payload = try unpackBackup(data)
        guard let root = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw invalidCatalog
        }
        let backup = (root["data"] as? [String: Any]) ?? root
        let collections = playlistObjects(in: root, backup: backup)
        let standalone = root["songs"] as? [[String: Any]] ?? []
        let recognized = root["songs"] is [Any] || root["playlists"] is [Any]
            || ["playList_v2", "playListPart_v2", "allData_v2"].contains(root["type"] as? String ?? "")
        guard recognized, !collections.isEmpty || backup["list"] is [Any] || root["songs"] is [Any]
                || root["playlists"] is [Any] || root["playList"] is [Any] || root["data"] is [Any] else {
            throw invalidCatalog
        }
        let playlists = collections.prefix(200).enumerated().compactMap { index, item -> MusicPlaylist? in
            guard let name = trimmed(item["name"] as? String) else { return nil }
            let entries = (item["songs"] ?? item["list"]) as? [[String: Any]] ?? []
            return MusicPlaylist(
                id: "\(catalogID):\(index)", name: String(name.prefix(160)),
                tracks: uniqueTracks(entries.prefix(1_000).compactMap { track($0, catalogID: catalogID) })
            )
        }
        let songs = uniqueTracks(standalone.prefix(4_000).compactMap { track($0, catalogID: catalogID) })
        return Self(songs: songs, playlists: playlists)
    }

    private static func playlistObjects(in root: [String: Any], backup: [String: Any]) -> [[String: Any]] {
        if let collections = (root["playlists"] ?? root["playList"]) as? [[String: Any]] { return collections }
        if let collections = root["data"] as? [[String: Any]] { return collections }
        if backup["list"] is [Any] { return [backup] }
        return []
    }

    private static func track(_ entry: [String: Any], catalogID: UUID) -> MusicTrack? {
        guard let title = trimmed((entry["title"] ?? entry["name"]) as? String) else { return nil }
        let artist = String((((entry["artist"] ?? entry["singer"]) as? String) ?? "").prefix(120))
        let duration = (entry["duration"] as? Int).map { max(0, min($0, 86_400)) }
            ?? intervalSeconds(entry["interval"] as? String)
        if let value = entry["url"] as? String, let url = URL(string: value), isHTTPS(url) {
            let key = (entry["id"] as? String).map { String($0.prefix(200)) } ?? url.absoluteString
            return MusicTrack(id: "\(catalogID):\(key)", title: String(title.prefix(160)), artist: artist,
                              duration: duration, url: url, catalogID: catalogID)
        }
        guard let platform = (entry["platform"] ?? entry["source"]) as? String,
              ["kw", "kg", "tx", "wy", "mg"].contains(platform) else { return nil }
        var info = entry["musicInfo"] as? [String: Any] ?? entry
        let metadata = info.removeValue(forKey: "meta") as? [String: Any] ?? [:]
        let fields = [("songmid", "songId"), ("img", "picUrl"), ("types", "qualitys"), ("_types", "_qualitys"),
                      ("albumName", "albumName"), ("albumId", "albumId"), ("hash", "hash"), ("albumAudioId", "albumAudioId"),
                      ("strMediaMid", "strMediaMid"), ("albumMid", "albumMid"), ("songId", "id"),
                      ("copyrightId", "copyrightId"), ("lrcUrl", "lrcUrl"), ("mrcUrl", "mrcUrl"), ("trcUrl", "trcUrl")]
        for (key, sourceKey) in fields where info[key] == nil { info[key] = metadata[sourceKey] }
        info["name"] = info["name"] ?? title
        info["singer"] = info["singer"] ?? artist
        info["source"] = info["source"] ?? platform
        info["img"] = info["img"] ?? ""
        info["albumId"] = info["albumId"] ?? ""
        info["typeUrl"] = info["typeUrl"] ?? [String: String]()
        let identifiers = [info["songmid"], metadata["songId"], info["songId"], info["hash"], entry["id"], info["id"]]
        guard let key = identifiers.compactMap({ ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }).first,
              !key.isEmpty, key.utf8.count <= 240,
              let encoded = try? JSONSerialization.data(withJSONObject: info, options: .sortedKeys),
              encoded.count <= 8_192 else { return nil }
        return MusicTrack(id: "\(platform):\(key)", title: String(title.prefix(160)), artist: artist,
                          duration: duration, platform: platform, musicInfo: encoded)
    }

    static func uniqueTracks(_ tracks: [MusicTrack]) -> [MusicTrack] {
        var seen: Set<String> = []
        return tracks.filter { seen.insert($0.id).inserted }
    }

    static func trimmed(_ input: String?) -> String? {
        guard let value = input?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
            && url.absoluteString.utf8.count <= 4_096
    }

    static func formatInterval(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func formatPlayCount(_ count: Int) -> String {
        guard count > 0 else { return "" }
        if count >= 100_000_000 {
            let value = Double(count) / 100_000_000.0
            let formatted = String(format: "%.1f", value)
            return "\(formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted)亿"
        }
        if count >= 10_000 {
            let value = Double(count) / 10_000.0
            let formatted = String(format: "%.1f", value)
            return "\(formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted)万"
        }
        return "\(count)"
    }

    private static func intervalSeconds(_ interval: String?) -> Int {
        guard let components = interval?.split(separator: ":"), (2...3).contains(components.count) else { return 0 }
        let values = components.compactMap { Int($0) }
        guard components.count == values.count, values.allSatisfy({ (0...999).contains($0) }) else { return 0 }
        return min(86_400, values.reduce(0) { $0 * 60 + $1 })
    }

    private static func unpackBackup(_ data: Data) throws -> Data {
        guard data.count <= maxBytes else { throw invalidCatalog }
        guard data.starts(with: [0x1f, 0x8b]) else { return data }
        var stream = z_stream()
        let streamSize = Int32(MemoryLayout<z_stream>.size)
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, streamSize) == Z_OK else { throw invalidCatalog }
        defer { inflateEnd(&stream) }
        let capacity = maxBytes + 1
        var output = Data(count: capacity)
        let result = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(data.count)
                stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = UInt32(capacity)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END, stream.total_out <= maxBytes else { throw invalidCatalog }
        output.count = Int(stream.total_out)
        return output
    }

    private static var invalidCatalog: PluginError { .invalid("无法识别曲库。请选择洛雪歌单备份或曲库 JSON。") }
}
