import Foundation
import Observation
import UntitledCore

struct MusicPlaylist: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var tracks: [MusicTrack]
}

@MainActor @Observable
final class MusicLibrary {
    static let playlistLimit = 20
    static let trackLimit = 100
    private static let fileLimit = 1_048_576

    private(set) var playlists: [MusicPlaylist] = []
    private(set) var loadFailed = false
    private let file: URL

    init(file: URL) {
        self.file = file
        reload()
    }

    func reload() {
        do {
            playlists = try readPlaylists()
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }

    @discardableResult
    func create(named name: String, adding track: MusicTrack? = nil) throws -> UUID {
        guard playlists.count < Self.playlistLimit else {
            throw PluginError.invalid("最多保存 \(Self.playlistLimit) 个歌单。")
        }
        let list = MusicPlaylist(id: UUID(), name: try validatedName(name), tracks: track.map { [$0] } ?? [])
        try save(playlists + [list])
        return list.id
    }

    func rename(_ id: UUID, to name: String) throws {
        let name = try validatedName(name, excluding: id)
        try edit(id) { $0.name = name }
    }

    func delete(_ id: UUID) throws {
        try save(playlists.filter { $0.id != id })
    }

    func add(_ track: MusicTrack, to id: UUID) throws {
        try edit(id) { list in
            guard !list.tracks.contains(where: { $0.id == track.id }) else { return }
            guard list.tracks.count < Self.trackLimit else {
                throw PluginError.invalid("每个歌单最多保存 \(Self.trackLimit) 首歌曲。")
            }
            list.tracks.append(track)
        }
    }

    func remove(_ track: MusicTrack, from id: UUID) throws {
        try edit(id) { $0.tracks.removeAll { $0.id == track.id } }
    }

    private func readPlaylists() throws -> [MusicPlaylist] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return []
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.fileLimit + 1) ?? Data()
        guard data.count <= Self.fileLimit else { throw CocoaError(.fileReadCorruptFile) }
        let lists = try JSONDecoder().decode([MusicPlaylist].self, from: data)
        guard lists.count <= Self.playlistLimit,
              Set(lists.map(\.id)).count == lists.count,
              lists.allSatisfy({ list in
                  list.tracks.count <= Self.trackLimit && Set(list.tracks.map(\.id)).count == list.tracks.count
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return lists
    }

    private func validatedName(_ input: String, excluding id: UUID? = nil) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64, name.utf8.count <= 256 else {
            throw PluginError.invalid("请输入 1–64 个字符作为歌单名称。")
        }
        guard !playlists.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw PluginError.invalid("已经有同名歌单。")
        }
        return name
    }

    private func edit(_ id: UUID, change: (inout MusicPlaylist) throws -> Void) throws {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else {
            throw PluginError.invalid("此歌单已不存在。")
        }
        var updated = playlists
        try change(&updated[index])
        try save(updated)
    }

    private func save(_ updated: [MusicPlaylist]) throws {
        guard !loadFailed else {
            throw PluginError.invalid("现有歌单无法读取。请恢复歌单文件后重试。")
        }
        let data = try JSONEncoder().encode(updated)
        guard data.count <= Self.fileLimit else {
            throw PluginError.invalid("歌单存储空间已满，请移除一些歌曲。")
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            throw PluginError.invalid("无法保存歌单。请检查可用空间和 Untitled 的文件权限后重试。")
        }
        playlists = updated
    }
}
