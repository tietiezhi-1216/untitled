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

    enum ActiveSourceState: Equatable {
        case idle, initializing, ready, failed(String)

        var label: String {
            switch self {
            case .idle: "待命"
            case .initializing: "正在初始化…"
            case .ready: "已就绪"
            case .failed(let reason): "不可用：\(reason)"
            }
        }
    }

    private struct CachedPlayURL {
        let url: URL
        let note: String?
        let expiresAt: Date
    }

    private static let cacheLimit = 64
    private static let cacheTTL: TimeInterval = 600

    var query = ""
    var searchScope: MusicSearchScope = .all
    var message: String?
    private(set) var searchState: SearchState = .idle
    private(set) var importing = false
    private(set) var activeSourceState: ActiveSourceState = .idle
    let library: MusicLibrary

    @ObservationIgnored private let runtime = LXSourceRuntime()
    @ObservationIgnored private var urlCache: [String: CachedPlayURL] = [:]
    @ObservationIgnored private var cacheOrder: [String] = []
    @ObservationIgnored private(set) lazy var playback = MusicPlayback(resolve: { [weak self] track, forceRefresh in
        guard let self else { throw PluginError.invalid("音乐模块已停用。") }
        return try await self.resolve(track, forceRefresh: forceRefresh)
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

    var hasCatalog: Bool { !library.catalogSources.isEmpty }

    func search() {
        guard active else { return }
        cancelSearch()
        guard let text = MusicCatalog.trimmed(query) else { return }
        guard text.count <= 100, text.utf8.count <= 400 else {
            searchState = .failed("请输入不超过 100 个字符的关键词。")
            return
        }
        let files = library.catalogSources.map { ($0.id, library.file(for: $0)) }
        let scope = searchScope
        searchState = .searching
        searchTask = Task { [weak self] in
            do {
                var matches = try await Self.find(text, in: files)
                async let onlineSongs = MusicOnlineSearch.searchSongs(text, scope: scope)
                async let onlinePlaylists = MusicOnlineSearch.searchPlaylists(text)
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
        let fallbackName = MusicCatalog.trimmed(url.deletingPathExtension().lastPathComponent) ?? kind.title
        let explicitName = MusicCatalog.trimmed(name)
        importTask = Task { [weak self] in
            guard let self else { return }
            defer { importing = false; importTask = nil }
            do {
                let data = try await MusicInput.importData(url, limit: kind.byteLimit)
                var label = explicitName ?? fallbackName
                var source = MusicSourceEntry(id: UUID(), name: String(label.prefix(120)), kind: kind)
                switch kind {
                case .script:
                    let inspected = try await LXMusicSource.inspect(data)
                    if explicitName == nil, let metaName = MusicCatalog.trimmed(inspected.meta.name) {
                        label = metaName
                    }
                    source = MusicSourceEntry(
                        id: source.id,
                        name: String(label.prefix(120)),
                        kind: .script,
                        platforms: inspected.platforms,
                        version: MusicCatalog.trimmed(inspected.meta.version),
                        author: MusicCatalog.trimmed(inspected.meta.author),
                        summary: MusicCatalog.trimmed(inspected.meta.description)
                    )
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

    func selectScript(_ source: MusicSourceEntry) {
        guard active, source.kind == .script, library.selectedScript?.id != source.id else { return }
        perform {
            try library.selectScript(source.id)
            clearCache()
            activeSourceState = .idle
            let runtime = self.runtime
            Task { await runtime.shutdown() }
        }
    }

    func setPreferredQuality(_ quality: MusicQuality) {
        guard active, library.preferredQuality != quality else { return }
        perform {
            try library.setPreferredQuality(quality)
            clearCache()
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
        let removingSelected = library.selectedScript?.id == source.id
        perform {
            playback.stop()
            cancelSearch()
            try library.delete(source)
            if removingSelected {
                clearCache()
                activeSourceState = .idle
                let runtime = self.runtime
                Task { await runtime.shutdown() }
            }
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
        clearCache()
        activeSourceState = .idle
        let runtime = self.runtime
        Task { await runtime.shutdown() }
    }

    nonisolated func loadPlaylist(_ item: MusicPlaylist) async -> MusicPlaylist {
        await MusicOnlineSearch.loadPlaylist(item)
    }

    // MARK: - Single-source resolution + cross-platform fallback (`findMusic`)

    private func resolve(_ track: MusicTrack, forceRefresh: Bool) async throws -> (url: URL, note: String?) {
        if let url = track.url, MusicCatalog.isHTTPS(url),
           library.catalogSources.contains(where: { $0.id == track.catalogID }) {
            return (url, nil)
        }
        guard let source = library.selectedScript else {
            throw PluginError.invalid("请先在音源页添加并选择一个洛雪音源。")
        }
        guard let platform = track.platform, let info = track.musicInfo else {
            throw PluginError.invalid("这首歌曲缺少平台播放信息。")
        }
        let qualityPref = library.preferredQuality.rawValue
        let cacheKey = "\(source.id.uuidString):\(track.id):\(qualityPref)"
        if forceRefresh {
            urlCache.removeValue(forKey: cacheKey)
        } else if let cached = cachedURL(for: cacheKey) {
            return (cached.url, cached.note)
        }

        guard let script = try MusicInput.readFile(library.file(for: source), limit: source.kind.byteLimit) else {
            activeSourceState = .failed("音源脚本文件丢失")
            throw PluginError.invalid("当前选中的音源脚本文件不存在，请重新导入。")
        }

        // 1. Initialize or reuse the single persistent LX helper process.
        if activeSourceState != .ready { activeSourceState = .initializing }
        let capabilities: LXSourceCapabilities
        do {
            capabilities = try await runtime.prepare(sourceID: source.id, script: script)
            activeSourceState = .ready
            library.updateScriptInfo(id: source.id, platforms: capabilities.platforms, meta: capabilities.meta)
        } catch {
            if !Task.isCancelled {
                activeSourceState = .failed(error.localizedDescription)
            }
            throw error
        }

        var lastError: Error = PluginError.invalid("当前音源「\(source.name)」无法获取这首歌的播放地址。")

        // 2. Try the original platform with quality downgrade (e.g. 320k -> 128k).
        if let supported = capabilities.platforms[platform] {
            if let playable = try await resolveWithDowngrade(
                sourceID: source.id, script: script, platform: platform,
                musicInfo: info, preferredQuality: qualityPref, supportedQualities: supported
            ) {
                let note = playable.quality != qualityPref ? "\(source.name) · \(playable.quality)" : nil
                storeCache(key: cacheKey, url: playable.url, note: note)
                return (playable.url, note)
            } else {
                lastError = PluginError.invalid("「\(source.name)」未拿到可播放的音频流。")
            }
        } else {
            lastError = PluginError.invalid("「\(source.name)」不支持 \(MusicPlatform.displayName(for: platform) ?? platform) 平台。")
        }

        // 3. Cross-platform fallback (`findMusic`): search matching song on other platforms supported by THIS source.
        try Task.checkCancellation()
        let fallbackPlatforms = capabilities.platforms.keys
            .compactMap(MusicPlatform.init(rawValue:))
            .filter { $0.rawValue != platform }
        if !fallbackPlatforms.isEmpty {
            let alternatives = await MusicOnlineSearch.findAlternatives(for: track, in: fallbackPlatforms)
            for candidate in alternatives {
                try Task.checkCancellation()
                guard let altPlatform = candidate.platform,
                      let altInfo = candidate.musicInfo,
                      let altSupported = capabilities.platforms[altPlatform] else { continue }
                if let playable = try await resolveWithDowngrade(
                    sourceID: source.id, script: script, platform: altPlatform,
                    musicInfo: altInfo, preferredQuality: qualityPref, supportedQualities: altSupported
                ) {
                    let label = MusicPlatform.displayName(for: altPlatform) ?? altPlatform
                    let note = "已换源至 \(label) · \(playable.quality)"
                    storeCache(key: cacheKey, url: playable.url, note: note)
                    return (playable.url, note)
                }
            }
        }

        try Task.checkCancellation()
        throw lastError
    }

    private func resolveWithDowngrade(
        sourceID: UUID, script: Data, platform: String, musicInfo: Data,
        preferredQuality: String, supportedQualities: [String]
    ) async throws -> (url: URL, quality: String)? {
        let qualities = MusicQuality.candidates(preferred: preferredQuality, supported: supportedQualities)
        for quality in qualities {
            try Task.checkCancellation()
            do {
                let rawURL = try await runtime.resolve(
                    sourceID: sourceID, script: script,
                    platform: platform, quality: quality, musicInfo: musicInfo
                )
                try Task.checkCancellation()
                if let verified = await LXMusicSource.probePlayable(rawURL) {
                    return (verified, quality)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return nil
    }

    private func cachedURL(for key: String) -> CachedPlayURL? {
        guard let entry = urlCache[key] else { return nil }
        if entry.expiresAt <= Date() {
            urlCache.removeValue(forKey: key)
            cacheOrder.removeAll { $0 == key }
            return nil
        }
        return entry
    }

    private func storeCache(key: String, url: URL, note: String?) {
        urlCache[key] = CachedPlayURL(url: url, note: note, expiresAt: Date().addingTimeInterval(Self.cacheTTL))
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > Self.cacheLimit {
            let evicted = cacheOrder.removeFirst()
            urlCache.removeValue(forKey: evicted)
        }
    }

    private func clearCache() {
        urlCache.removeAll()
        cacheOrder.removeAll()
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
