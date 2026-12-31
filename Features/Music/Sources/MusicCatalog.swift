import Foundation
import UntitledCore
import zlib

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
