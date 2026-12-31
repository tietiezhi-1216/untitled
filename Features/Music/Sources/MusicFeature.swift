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

    private struct PlatformHealth {
        var consecutiveFailures = 0
        var deprioritizedUntil: Date = .distantPast
    }

    private enum FallbackRaceOutcome: Sendable {
        case playable(platform: String, url: URL, quality: String, isOriginal: Bool)
        case failed(platform: String, cancelled: Bool)
    }

    private static let cacheLimit = 64
    private static let cacheTTL: TimeInterval = 600
    private static let platformCooldown: TimeInterval = 180
    private static let platformFailureThreshold = 2

    var query = ""
    var searchScope: MusicSearchScope = .all
    var message: String?
    private(set) var searchState: SearchState = .idle
    private(set) var importing = false
    private(set) var activeSourceState: ActiveSourceState = .idle
    private(set) var toplists: [MusicPlaylist] = []
    private(set) var recommendedPlaylists: [MusicPlaylist] = []
    private(set) var selectedPlaylistCategory: MusicPlaylistCategory = .recommended
    private(set) var loadingDiscover = false
    private(set) var discoverFailed = false
    let library: MusicLibrary

    @ObservationIgnored private let runtime = LXSourceRuntime()
    @ObservationIgnored private var urlCache: [String: CachedPlayURL] = [:]
    @ObservationIgnored private var cacheOrder: [String] = []
    @ObservationIgnored private var platformHealth: [String: PlatformHealth] = [:]
    @ObservationIgnored private var cachedCategoryPlaylists: [MusicPlaylistCategory: [MusicPlaylist]] = [:]
    @ObservationIgnored private(set) lazy var playback = MusicPlayback(resolve: { [weak self] track, forceRefresh, onStatus in
        guard let self else { throw PluginError.invalid("音乐模块已停用。") }
        return try await self.resolve(track, forceRefresh: forceRefresh, onStatus: onStatus)
    }, didStart: { [weak self] track in
        guard let self else { return }
        do { try library.remember(track) }
        catch { message = error.localizedDescription }
    })

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var discoverTask: Task<Void, Never>?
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
            platformHealth.removeAll()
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
                platformHealth.removeAll()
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
        discoverTask?.cancel()
        discoverTask = nil
        cancelSearch()
        playback.deactivate()
        clearCache()
        platformHealth.removeAll()
        cachedCategoryPlaylists.removeAll()
        activeSourceState = .idle
        let runtime = self.runtime
        Task { await runtime.shutdown() }
    }

    func loadDiscoverIfNeeded() {
        guard active else { return }
        if !toplists.isEmpty, let cached = cachedCategoryPlaylists[selectedPlaylistCategory], !cached.isEmpty {
            recommendedPlaylists = cached
            discoverFailed = false
            return
        }
        loadDiscover(category: selectedPlaylistCategory, force: false)
    }

    func selectPlaylistCategory(_ category: MusicPlaylistCategory) {
        guard active else { return }
        selectedPlaylistCategory = category
        if let cached = cachedCategoryPlaylists[category], !cached.isEmpty {
            discoverTask?.cancel()
            discoverTask = nil
            recommendedPlaylists = cached
            loadingDiscover = false
            discoverFailed = false
            return
        }
        loadDiscover(category: category, force: false)
    }

    func reloadDiscover() {
        guard active else { return }
        cachedCategoryPlaylists.removeValue(forKey: selectedPlaylistCategory)
        loadDiscover(category: selectedPlaylistCategory, force: true)
    }

    func recordPlaylistOpened(_ playlist: MusicPlaylist) {
        guard active else { return }
        do { try library.rememberPlaylist(playlist) }
        catch { message = error.localizedDescription }
    }

    func loadPlaylist(_ item: MusicPlaylist) async -> MusicPlaylist {
        if item.id.hasPrefix("online:") {
            return await MusicOnlineSearch.loadPlaylist(item)
        }
        if !item.tracks.isEmpty { return item }
        // Rehydrate local catalog playlist reopened from history (`<catalogUUID>:<index>`).
        let parts = item.id.split(separator: ":", maxSplits: 1)
        guard parts.count == 2,
              let catalogID = UUID(uuidString: String(parts[0])),
              let source = library.catalogSources.first(where: { $0.id == catalogID }) else {
            return item
        }
        let file = library.file(for: source)
        let targetID = item.id
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? MusicInput.readFile(file, limit: MusicCatalog.maxBytes),
                  let catalog = try? MusicCatalog.decode(data, catalogID: catalogID),
                  let match = catalog.playlists.first(where: { $0.id == targetID }) else {
                return item
            }
            return match
        }.value
    }

    private func loadDiscover(category: MusicPlaylistCategory, force: Bool) {
        discoverTask?.cancel()
        loadingDiscover = true
        discoverFailed = false
        let needToplists = force || toplists.isEmpty
        discoverTask = Task { [weak self] in
            async let chartsTask: [MusicPlaylist]? = needToplists ? MusicOnlineSearch.fetchToplists() : nil
            async let listsTask = MusicOnlineSearch.fetchRecommendedPlaylists(category: category)
            let charts = await chartsTask
            let lists = await listsTask
            guard !Task.isCancelled, let self, self.active else { return }
            if let charts, !charts.isEmpty {
                self.toplists = charts
            }
            if !lists.isEmpty {
                self.cachedCategoryPlaylists[category] = lists
            }
            if self.selectedPlaylistCategory == category {
                self.recommendedPlaylists = lists
                self.discoverFailed = self.toplists.isEmpty && lists.isEmpty
                self.loadingDiscover = false
            }
            self.discoverTask = nil
        }
    }

    // MARK: - Single-source resolution + fast concurrent cross-platform fallback (`findMusic`)

    private func resolve(_ track: MusicTrack, forceRefresh: Bool,
                         onStatus: @escaping @MainActor (String) -> Void) async throws -> (url: URL, note: String?) {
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
        if activeSourceState != .ready {
            activeSourceState = .initializing
            onStatus("正在初始化音源…")
        }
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

        onStatus("正在解析播放地址…")
        var lastError: Error = PluginError.invalid("当前音源「\(source.name)」无法获取这首歌的播放地址。")
        var remainingOriginalQualities: [String] = []

        // 2. Fast path: try the original platform at the top preferred quality first (~0.7-1.2s).
        if let supported = capabilities.platforms[platform] {
            let orderedQualities = MusicQuality.candidates(preferred: qualityPref, supported: supported)
            if let primaryQuality = orderedQualities.first {
                remainingOriginalQualities = Array(orderedQualities.dropFirst())
                if let verified = try await resolveSingle(
                    sourceID: source.id, script: script, platform: platform,
                    musicInfo: info, quality: primaryQuality
                ) {
                    recordPlatformSuccess(platform)
                    let note = primaryQuality != qualityPref ? "\(source.name) · \(primaryQuality)" : nil
                    storeCache(key: cacheKey, url: verified, note: note)
                    return (verified, note)
                }
                lastError = PluginError.invalid("「\(source.name)」未拿到可播放的音频流。")
            }
        } else {
            lastError = PluginError.invalid("「\(source.name)」不支持 \(MusicPlatform.displayName(for: platform) ?? platform) 平台。")
        }

        // 3. Concurrent fallback race: race original-platform quality downgrade alongside prioritized
        // cross-platform alternatives (`kw -> tx -> wy -> kg -> mg`, deprioritizing repeatedly failing platforms).
        try Task.checkCancellation()
        onStatus("正在跨平台换源…")
        let (primaryFallbacks, secondaryFallbacks) = splitFallbackPlatforms(
            capabilities: capabilities, excluding: platform
        )

        if let winner = try await raceFallbackWave(
            sourceID: source.id, script: script, track: track, capabilities: capabilities,
            preferredQuality: qualityPref,
            originalPlatform: remainingOriginalQualities.isEmpty ? nil : (platform, info, remainingOriginalQualities),
            fallbackPlatforms: primaryFallbacks
        ) {
            let note = noteForWinner(winner, sourceName: source.name, preferredQuality: qualityPref)
            storeCache(key: cacheKey, url: winner.url, note: note)
            return (winner.url, note)
        }

        if !secondaryFallbacks.isEmpty {
            try Task.checkCancellation()
            if let winner = try await raceFallbackWave(
                sourceID: source.id, script: script, track: track, capabilities: capabilities,
                preferredQuality: qualityPref,
                originalPlatform: nil,
                fallbackPlatforms: secondaryFallbacks
            ) {
                let note = noteForWinner(winner, sourceName: source.name, preferredQuality: qualityPref)
                storeCache(key: cacheKey, url: winner.url, note: note)
                return (winner.url, note)
            }
        }

        try Task.checkCancellation()
        throw lastError
    }

    private func resolveSingle(
        sourceID: UUID, script: Data, platform: String, musicInfo: Data, quality: String
    ) async throws -> URL? {
        try Task.checkCancellation()
        do {
            let rawURL = try await runtime.resolve(
                sourceID: sourceID, script: script,
                platform: platform, quality: quality, musicInfo: musicInfo
            )
            try Task.checkCancellation()
            return await LXMusicSource.probePlayable(rawURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func raceFallbackWave(
        sourceID: UUID, script: Data, track: MusicTrack, capabilities: LXSourceCapabilities,
        preferredQuality: String,
        originalPlatform: (platform: String, info: Data, qualities: [String])?,
        fallbackPlatforms: [MusicPlatform]
    ) async throws -> (platform: String, url: URL, quality: String, isOriginal: Bool)? {
        guard originalPlatform != nil || !fallbackPlatforms.isEmpty else { return nil }
        let runtime = self.runtime
        let winner = await withTaskGroup(of: FallbackRaceOutcome.self) { group in
            if let original = originalPlatform {
                group.addTask {
                    for quality in original.qualities {
                        if Task.isCancelled { return .failed(platform: original.platform, cancelled: true) }
                        if let rawURL = try? await runtime.resolve(
                            sourceID: sourceID, script: script,
                            platform: original.platform, quality: quality, musicInfo: original.info,
                            timeout: .seconds(8)
                        ), !Task.isCancelled, let verified = await LXMusicSource.probePlayable(rawURL) {
                            return .playable(platform: original.platform, url: verified, quality: quality, isOriginal: true)
                        }
                    }
                    return .failed(platform: original.platform, cancelled: Task.isCancelled)
                }
            }

            for altPlatform in fallbackPlatforms {
                let code = altPlatform.rawValue
                guard let supported = capabilities.platforms[code] else { continue }
                let ordered = MusicQuality.candidates(preferred: preferredQuality, supported: supported)
                let qualities: [String]
                if ordered.count <= 2 {
                    qualities = ordered
                } else if let first = ordered.first, let last = ordered.last {
                    qualities = first == last ? [first] : [first, last]
                } else {
                    qualities = ordered
                }
                guard !qualities.isEmpty else { continue }
                group.addTask {
                    guard let candidate = await MusicOnlineSearch.bestAlternative(for: track, on: altPlatform, timeout: 3.5),
                          !Task.isCancelled, let altInfo = candidate.musicInfo else {
                        return .failed(platform: code, cancelled: Task.isCancelled)
                    }
                    var attemptedResolve = false
                    for quality in qualities {
                        if Task.isCancelled { return .failed(platform: code, cancelled: true) }
                        attemptedResolve = true
                        if let rawURL = try? await runtime.resolve(
                            sourceID: sourceID, script: script,
                            platform: code, quality: quality, musicInfo: altInfo,
                            timeout: .seconds(8)
                        ), !Task.isCancelled, let verified = await LXMusicSource.probePlayable(rawURL) {
                            return .playable(platform: code, url: verified, quality: quality, isOriginal: false)
                        }
                    }
                    return .failed(platform: code, cancelled: Task.isCancelled || !attemptedResolve)
                }
            }

            var winner: (platform: String, url: URL, quality: String, isOriginal: Bool)?
            for await outcome in group {
                switch outcome {
                case .playable(let code, let url, let quality, let isOriginal):
                    recordPlatformSuccess(code)
                    winner = (code, url, quality, isOriginal)
                    group.cancelAll()
                case .failed(let code, let cancelled):
                    if !cancelled {
                        recordPlatformFailure(code)
                    }
                }
                if winner != nil { break }
            }
            return winner
        }
        try Task.checkCancellation()
        return winner
    }

    private func splitFallbackPlatforms(
        capabilities: LXSourceCapabilities, excluding original: String
    ) -> (primary: [MusicPlatform], secondary: [MusicPlatform]) {
        let now = Date()
        let supported = MusicPlatform.fallbackPriority.filter {
            $0.rawValue != original && capabilities.platforms[$0.rawValue] != nil
        }
        let healthy = supported.filter { (platformHealth[$0.rawValue]?.deprioritizedUntil ?? .distantPast) <= now }
        let deprioritized = supported.filter { (platformHealth[$0.rawValue]?.deprioritizedUntil ?? .distantPast) > now }
        let ordered = healthy + deprioritized
        guard !ordered.isEmpty else { return ([], []) }
        let waveOneCount = min(healthy.isEmpty ? ordered.count : healthy.count, 3)
        let primary = Array(ordered.prefix(max(1, min(waveOneCount, ordered.count))))
        let secondary = Array(ordered.dropFirst(primary.count))
        return (primary, secondary)
    }

    private func recordPlatformSuccess(_ code: String) {
        platformHealth[code] = PlatformHealth()
    }

    private func recordPlatformFailure(_ code: String) {
        var entry = platformHealth[code] ?? PlatformHealth()
        entry.consecutiveFailures += 1
        if entry.consecutiveFailures >= Self.platformFailureThreshold {
            entry.deprioritizedUntil = Date().addingTimeInterval(Self.platformCooldown)
        }
        platformHealth[code] = entry
    }

    private func noteForWinner(
        _ winner: (platform: String, url: URL, quality: String, isOriginal: Bool),
        sourceName: String, preferredQuality: String
    ) -> String? {
        if winner.isOriginal {
            return winner.quality != preferredQuality ? "\(sourceName) · \(winner.quality)" : nil
        }
        let label = MusicPlatform.displayName(for: winner.platform) ?? winner.platform
        return "已换源至 \(label) · \(winner.quality)"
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
