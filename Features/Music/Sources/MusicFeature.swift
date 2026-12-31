import Foundation
import Observation
import UntitledCore

@MainActor @Observable
final class MusicModel {
    struct Matches: Equatable, Sendable {
        var songs: [MusicTrack] = []
        var playlists: [MusicPlaylist] = []
    }

    enum SearchState: Equatable {
        case idle, searching, results(Matches), failed(String)
    }

    var query = ""
    var message: String?
    private(set) var searchState: SearchState = .idle
    private(set) var importing = false
    let library: MusicLibrary
    @ObservationIgnored private(set) lazy var playback = MusicPlayback(resolve: { [library] track in
        try await Self.resolve(track, in: library)
    }, didStart: { [weak self] track in
        guard let self else { return }
        do { try library.remember(track) }
        catch { message = error.localizedDescription }
    })

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var active = true

    init(directory: URL) {
        library = MusicLibrary(directory: directory)
    }

    var hasCatalog: Bool { library.sources.contains { $0.kind == .catalog } }

    func search() {
        guard active else { return }
        cancelSearch()
        guard let text = MusicCatalog.trimmed(query) else { return }
        guard text.count <= 100, text.utf8.count <= 400 else {
            searchState = .failed("请输入不超过 100 个字符的关键词。")
            return
        }
        let files = library.sources.filter { $0.kind == .catalog }.map { ($0.id, library.file(for: $0)) }
        searchState = .searching
        searchTask = Task { [weak self] in
            do {
                var matches = try await Self.find(text, in: files)
                async let onlineSongs = Self.searchOnline(text)
                async let onlinePlaylists = Self.searchPlaylistsOnline(text)
                let songs = await onlineSongs
                let playlists = await onlinePlaylists
                try Task.checkCancellation()
                matches.songs = Array(MusicCatalog.uniqueTracks(matches.songs + songs).prefix(100))
                matches.playlists = Array((matches.playlists + playlists).prefix(50))
                self?.searchState = .results(matches)
            } catch {
                guard !Task.isCancelled else { return }
                self?.searchState = .failed("无法读取曲库，请检查音源列表中的曲库。")
            }
            self?.searchTask = nil
        }
    }

    func add(_ kind: MusicSourceEntry.Kind, url: URL, name: String) {
        guard active, !importing else { return }
        importing = true
        message = nil
        let label = MusicCatalog.trimmed(name) ?? MusicCatalog.trimmed(url.deletingPathExtension().lastPathComponent) ?? kind.title
        importTask = Task { [weak self] in
            guard let self else { return }
            defer { importing = false; importTask = nil }
            do {
                let data = try await MusicInput.importData(url, limit: kind.byteLimit)
                var source = MusicSourceEntry(id: UUID(), name: String(label.prefix(120)), kind: kind)
                switch kind {
                case .script:
                    source.platforms = try await LXMusicSource.inspect(data).platforms
                case .catalog:
                    _ = try MusicCatalog.decode(data, catalogID: source.id)
                }
                try Task.checkCancellation()
                try library.add(source, data: data)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    func cancelImport() { importTask?.cancel() }

    func perform(_ change: () throws -> Void) {
        guard active else { return }
        do {
            try change()
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    func remove(_ source: MusicSourceEntry) {
        perform {
            playback.stop()
            cancelSearch()
            try library.delete(source)
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchState = .idle
    }

    func deactivate() {
        active = false
        importTask?.cancel()
        cancelSearch()
        playback.deactivate()
    }

    private nonisolated static func find(_ text: String, in files: [(UUID, URL)]) async throws -> Matches {
        var results = Matches()
        for (id, file) in files {
            try Task.checkCancellation()
            guard let data = try MusicInput.readFile(file, limit: MusicCatalog.maxBytes) else { continue }
            let catalog = try MusicCatalog.decode(data, catalogID: id)
            let songs = (catalog.songs + catalog.playlists.flatMap(\.tracks)).filter {
                $0.title.localizedStandardContains(text) || $0.artist.localizedStandardContains(text)
            }
            results.songs = Array(MusicCatalog.uniqueTracks(results.songs + songs).prefix(100))
            results.playlists.append(contentsOf: catalog.playlists.filter { $0.name.localizedStandardContains(text) }
                .prefix(max(0, 50 - results.playlists.count)))
        }
        return results
    }

    private nonisolated static func cloudsearch(_ text: String, type: String, limit: Int = 30) async -> [String: Any] {
        guard var components = URLComponents(string: "https://music.163.com/api/cloudsearch/pc") else { return [:] }
        components.queryItems = [URLQueryItem(name: "s", value: text), URLQueryItem(name: "type", value: type),
                                 URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "offset", value: "0")]
        guard let url = components.url else { return [:] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Untitled", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any] else { return [:] }
        return result
    }

    private nonisolated static func makeTrack(_ song: [String: Any]) -> MusicTrack? {
        guard let id = song["id"] as? Int, let name = song["name"] as? String, !name.isEmpty else { return nil }
        let artists = (song["ar"] as? [[String: Any]] ?? song["artists"] as? [[String: Any]] ?? [])
            .compactMap { $0["name"] as? String }
        let artist = artists.joined(separator: " / ")
        let duration = ((song["dt"] as? Int) ?? 0) / 1000
        let album = song["al"] as? [String: Any] ?? [:]
        let info: [String: Any] = ["songmid": String(id), "name": name, "singer": artist, "source": "wy",
                                   "img": album["picUrl"] as? String ?? "",
                                   "albumId": String((album["id"] as? Int) ?? 0), "typeUrl": [String: String]()]
        guard let encoded = try? JSONSerialization.data(withJSONObject: info, options: .sortedKeys) else { return nil }
        return MusicTrack(id: "wy:\(id)", title: name, artist: artist, duration: duration,
                          platform: "wy", musicInfo: encoded, url: nil, catalogID: nil)
    }

    private nonisolated static func searchOnline(_ text: String) async -> [MusicTrack] {
        guard let songs = await cloudsearch(text, type: "1")["songs"] as? [[String: Any]] else { return [] }
        return songs.compactMap(makeTrack)
    }

    private nonisolated static func searchPlaylistsOnline(_ text: String) async -> [MusicPlaylist] {
        guard let playlists = await cloudsearch(text, type: "1000")["playlists"] as? [[String: Any]] else { return [] }
        return playlists.compactMap { item in
            guard let id = item["id"] as? Int, let name = item["name"] as? String, !name.isEmpty else { return nil }
            return MusicPlaylist(id: "online:\(id)", name: name, tracks: [], trackCount: item["trackCount"] as? Int)
        }
    }

    nonisolated func loadPlaylist(_ item: MusicPlaylist) async -> MusicPlaylist {
        guard item.id.hasPrefix("online:") else { return item }
        let identifier = String(item.id.dropFirst(7))
        guard var components = URLComponents(string: "https://music.163.com/api/v6/playlist/detail") else { return item }
        components.queryItems = [URLQueryItem(name: "id", value: identifier), URLQueryItem(name: "n", value: "100")]
        guard let url = components.url else { return item }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("Untitled", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let playlist = root["playlist"] as? [String: Any] else { return item }
        var songs = playlist["tracks"] as? [[String: Any]] ?? []
        let order = (playlist["trackIds"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? Int }
        let known = Set(songs.compactMap { $0["id"] as? Int })
        let missing = Array(order.prefix(100).filter { !known.contains($0) })
        if !missing.isEmpty, var detail = URLComponents(string: "https://music.163.com/api/v3/song/detail") {
            let query = missing.map { "{\"id\":\($0)}" }.joined(separator: ",")
            detail.queryItems = [URLQueryItem(name: "c", value: "[\(query)]")]
            if let detailURL = detail.url {
                var detailRequest = URLRequest(url: detailURL)
                detailRequest.timeoutInterval = 10
                detailRequest.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
                detailRequest.setValue("Untitled", forHTTPHeaderField: "User-Agent")
                if let (extraData, extraResponse) = try? await URLSession.shared.data(for: detailRequest),
                   (extraResponse as? HTTPURLResponse)?.statusCode == 200,
                   let extraRoot = try? JSONSerialization.jsonObject(with: extraData) as? [String: Any],
                   let extra = extraRoot["songs"] as? [[String: Any]] {
                    songs.append(contentsOf: extra)
                }
            }
        }
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        let tracks = MusicCatalog.uniqueTracks(songs.compactMap(Self.makeTrack)).sorted { a, b in
            guard let ai = Int(a.id.replacingOccurrences(of: "wy:", with: "")),
                  let bi = Int(b.id.replacingOccurrences(of: "wy:", with: "")) else { return false }
            return (position[ai] ?? Int.max) < (position[bi] ?? Int.max)
        }
        let count = playlist["trackCount"] as? Int ?? item.trackCount ?? tracks.count
        return MusicPlaylist(id: item.id, name: item.name, tracks: tracks, trackCount: count)
    }

    private static func resolve(_ track: MusicTrack, in library: MusicLibrary) async throws -> URL {
        if let url = track.url, MusicCatalog.isHTTPS(url),
           library.sources.contains(where: { $0.id == track.catalogID && $0.kind == .catalog }) {
            return url
        }
        guard let platform = track.platform, let info = track.musicInfo else {
            throw PluginError.invalid("请添加这首歌所在的曲库。")
        }
        var failure: Error = PluginError.invalid("请先添加支持此歌曲平台的洛雪音源。")
        for source in library.sources {
            try Task.checkCancellation()
            guard let qualities = source.platforms[platform],
                  let quality = qualities.contains("128k") ? "128k" : qualities.first,
                  let script = try MusicInput.readFile(library.file(for: source), limit: source.kind.byteLimit) else { continue }
            do { return try await LXMusicSource.resolve(script, platform: platform, musicInfo: info, quality: quality) }
            catch { failure = error }
        }
        try Task.checkCancellation()
        throw failure
    }
}

@MainActor package final class MusicFeature: FeatureModule {
    package let featureID: FeatureID = .music
    package let actions: Set<ActionKind> = []
    private var model: MusicModel?

    package init() {}

    func workspace(in host: AppStore) -> MusicModel? {
        guard host.isEnabled(featureID) else { return nil }
        if let model { return model }
        let directory = host.preferencesDirectory.appendingPathComponent("Music", isDirectory: true)
        let model = MusicModel(directory: directory)
        self.model = model
        return model
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        throw PluginError.invalid("音乐没有注册快捷键操作。")
    }

    package func didSetEnabled(_ enabled: Bool, in host: AppStore) {
        if !enabled { stop() }
    }

    package func prepareForQuit() async -> Bool {
        stop()
        return true
    }

    private func stop() {
        model?.deactivate()
        model = nil
    }
}
