import Foundation
import Observation
import UntitledCore

@MainActor @Observable
final class MusicModel {
    enum SearchState: Equatable {
        case idle
        case searching
        case results([MusicTrack])
        case failed(String)
    }

    var query = ""
    private(set) var searchState: SearchState = .idle
    let library: MusicLibrary
    let playback = MusicPlayback()

    @ObservationIgnored private let searchTracks: @Sendable (String) async throws -> [MusicTrack]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var active = true

    init(libraryFile: URL, searchTracks: @escaping @Sendable (String) async throws -> [MusicTrack] = AudiusMusicSource.search) {
        library = MusicLibrary(file: libraryFile)
        self.searchTracks = searchTracks
    }

    func search() {
        guard active else { return }
        cancelSearch()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.count <= AudiusMusicSource.queryLimit, text.utf8.count <= 400 else {
            searchState = .failed("请输入不超过 \(AudiusMusicSource.queryLimit) 个字符的关键词。")
            return
        }
        searchState = .searching
        searchTask = Task { [weak self, searchTracks] in
            do {
                let tracks = try await searchTracks(text)
                guard !Task.isCancelled else { return }
                self?.searchState = .results(tracks)
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? PluginError)?.localizedDescription
                    ?? "无法搜索 Audius，请检查网络后重试。"
                self?.searchState = .failed(message)
            }
            self?.searchTask = nil
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchState = .idle
    }

    func deactivate() {
        active = false
        cancelSearch()
        playback.deactivate()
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
        let file = host.preferencesDirectory.appendingPathComponent("music-playlists.json")
        let model = MusicModel(libraryFile: file)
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
