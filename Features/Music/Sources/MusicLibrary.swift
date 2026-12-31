import Foundation
import Observation
import UntitledCore

struct MusicSourceEntry: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, CaseIterable, Codable, Identifiable, Sendable {
        case script, catalog

        var id: Self { self }
        var title: String { self == .script ? "洛雪音源" : "曲库" }
        var byteLimit: Int { self == .script ? 2 * 1024 * 1024 : MusicCatalog.maxBytes }
    }

    let id: UUID
    let name: String
    let kind: Kind
    var platforms: [String: [String]] = [:]
}

@MainActor @Observable
final class MusicLibrary {
    static let sourceLimit = 16
    private static let stateLimit = 4 * 1024 * 1024

    private struct State: Codable {
        var sources: [MusicSourceEntry] = []
        var history: [MusicTrack] = []
        var favorites: [MusicTrack] = []
    }

    private struct LegacyPlaylist: Decodable { let tracks: [MusicTrack] }

    private let directory: URL
    private var state = State()
    private(set) var loadFailed = false

    var sources: [MusicSourceEntry] { state.sources }
    var history: [MusicTrack] { state.history }
    var favorites: [MusicTrack] { state.favorites }
    var favoriteIDs: Set<String> { Set(favorites.map(\.id)) }

    init(directory: URL) {
        self.directory = directory
        reload()
    }

    func reload() {
        do {
            if let data = try MusicInput.readFile(stateFile, limit: Self.stateLimit) {
                state = try JSONDecoder().decode(State.self, from: data)
            } else {
                let legacyFile = directory.deletingLastPathComponent().appendingPathComponent("music-playlists.json")
                let saved = try MusicInput.readFile(legacyFile, limit: 1_048_576)
                let legacy = try saved.map { try JSONDecoder().decode([LegacyPlaylist].self, from: $0) } ?? []
                state = State(favorites: Array(MusicCatalog.uniqueTracks(legacy.flatMap(\.tracks)).prefix(200)))
            }
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }

    func add(_ source: MusicSourceEntry, data: Data) throws {
        guard !loadFailed, sources.count < Self.sourceLimit else {
            throw PluginError.invalid(loadFailed ? "无法读取音乐资料，请恢复文件后重试。" : "最多可以添加 \(Self.sourceLimit) 个音源和曲库。")
        }
        guard data.count <= source.kind.byteLimit else { throw MusicInput.tooLarge }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = file(for: source)
        try data.write(to: file, options: .atomic)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try update { $0.sources.append(source) }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func delete(_ source: MusicSourceEntry) throws {
        try update { $0.sources.removeAll { $0.id == source.id } }
        do {
            try FileManager.default.removeItem(at: file(for: source))
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    func file(for source: MusicSourceEntry) -> URL {
        directory.appendingPathComponent(source.id.uuidString)
    }

    func remember(_ track: MusicTrack) throws {
        try update {
            $0.history.removeAll { $0.id == track.id }
            $0.history.insert(track, at: 0)
            $0.history = Array($0.history.prefix(100))
        }
    }

    func toggleFavorite(_ track: MusicTrack) throws {
        try update {
            if let index = $0.favorites.firstIndex(where: { $0.id == track.id }) {
                $0.favorites.remove(at: index)
            } else {
                guard $0.favorites.count < 200 else { throw PluginError.invalid("收藏已满，请先移除一些歌曲。") }
                $0.favorites.insert(track, at: 0)
            }
        }
    }

    func clearHistory() throws { try update { $0.history = [] } }

    private var stateFile: URL { directory.appendingPathComponent("library.json") }

    private func update(_ change: (inout State) throws -> Void) throws {
        guard !loadFailed else { throw PluginError.invalid("无法读取音乐资料，请恢复文件后重试。") }
        var updated = state
        try change(&updated)
        let data = try JSONEncoder().encode(updated)
        guard data.count <= Self.stateLimit else { throw PluginError.invalid("音乐资料已满，请清理历史或收藏。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: stateFile, options: .atomic)
        state = updated
    }
}

enum MusicInput {
    static var tooLarge: PluginError { .invalid("音源或曲库文件过大。") }

    static func readFile(_ file: URL, limit: Int) throws -> Data? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return nil
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw tooLarge }
        return data
    }

    static func importData(_ url: URL, limit: Int) async throws -> Data {
        if url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try readFile(url, limit: limit) else { throw PluginError.invalid("找不到要导入的文件。") }
            return data
        }
        guard MusicCatalog.isHTTPS(url) else { throw PluginError.invalid("请输入有效的 HTTPS 链接。") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: HTTPSRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url.map(MusicCatalog.isHTTPS) == true else {
            throw PluginError.network("无法下载音源或曲库，请检查链接。")
        }
        guard http.expectedContentLength <= limit else { throw tooLarge }
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else { throw tooLarge }
            result.append(byte)
        }
        return result
    }

    private final class HTTPSRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(MusicCatalog.isHTTPS) == true ? request : nil)
        }
    }
}
