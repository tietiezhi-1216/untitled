import AVFoundation
import Foundation
import Testing
@testable import UntitledCore
@testable import UntitledFeatureMusic

@Suite(.serialized)
@MainActor
struct MusicTests {
    @Test func decodesLXGzipBackupAndSuppliesPlaybackMetadata() throws {
        let encoded = "H4sIAAAAAAAA/6tWKqksSFWyUlAqyEms9MksLglILCqJLzNS0lFQSkksSQRKVStlpoBU5ABlQcJ5iblgHU+XzHk2c9aztT1Pe6eCxMHyVgrRMPXllfEmRsgans2Y/7S1EyRSnJmXnloEFtva/WL9VKAhzzq7QTKZeSWpRWWJOSA5A2MrQ7ABxfmlRcmpEDNB/NxUqMOK8/PSPUGWmRgBhRNzkkpz/WCu29D/bMF2kOrC0sSczJLKYojbYP41NLLIVqqNBcrHIymohoiDzc6sgij0VaoFgtjaWgD1mDJbLQEAAA=="
        let data = try #require(Data(base64Encoded: encoded))
        let catalog = try MusicCatalog.decode(data, catalogID: UUID())
        let list = try #require(catalog.playlists.first)
        let track = try #require(list.tracks.first)
        let musicInfo = try #require(track.musicInfo)
        let info = try #require(JSONSerialization.jsonObject(with: musicInfo) as? [String: Any])
        #expect(list.name == "夜晚歌单")
        #expect(track.title == "星光")
        #expect(track.platform == "wy")
        #expect(track.duration == 192)
        #expect(info["songmid"] as? Int == 42)
        #expect(info["albumName"] as? String == "小样")
        #expect((info["types"] as? [[String: String]])?.first?["type"] == "128k")
    }

    @Test func emptyLibraryAndExplicitCatalogSearchBySongAndPlaylist() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let libraryDirectory = directory.appendingPathComponent("Music")
        let model = MusicModel(directory: libraryDirectory)
        #expect(model.library.sources.isEmpty)
        #expect(model.library.favorites.isEmpty)
        #expect(model.library.history.isEmpty)
        model.query = "Moon"
        model.search()
        #expect(model.searchState == .idle)

        let catalog = directory.appendingPathComponent("catalog.json")
        let fixture = Data(#"""
        {"playlists":[{"name":"Moon Session","songs":[{"id":"song","title":"Moonrise","artist":"Test Band","duration":42,"url":"https://example.org/song.mp3"}]}]}
        """#.utf8)
        try fixture.write(to: catalog)
        model.add(.catalog, url: catalog, name: "My catalog")
        await waitUntil { !model.importing }
        let source = try #require(model.library.sources.first)
        #expect(source.kind == .catalog)
        #expect(source.name == "My catalog")
        model.search()
        await waitUntil { model.searchState != .searching }
        guard case .results(let matches) = model.searchState else {
            Issue.record("Expected catalog results")
            return
        }
        #expect(matches.songs.map(\.title) == ["Moonrise"])
        #expect(matches.playlists.map(\.name) == ["Moon Session"])
        model.query = "Test Band"
        model.search()
        model.cancelSearch()
        await Task.yield()
        #expect(model.searchState == .idle)
        model.remove(source)
        #expect(MusicLibrary(directory: libraryDirectory).sources.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: model.library.file(for: source).path))
    }

    @Test func favoritesAndHistoryPersistWithoutInjectingAnOldProvider() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = directory.appendingPathComponent("music-playlists.json")
        try Data(#"[{"name":"Saved","tracks":[{"id":"old","title":"Old track","artist":"Artist","duration":60}]}]"#.utf8)
            .write(to: legacy)
        let libraryDirectory = directory.appendingPathComponent("Music")
        let library = MusicLibrary(directory: libraryDirectory)
        #expect(library.sources.isEmpty)
        #expect(library.favorites.map(\.id) == ["old"])
        let track = sample("new")
        try library.toggleFavorite(track)
        try library.remember(track)
        try library.remember(sample("another"))
        try library.remember(track)
        let reloaded = MusicLibrary(directory: libraryDirectory)
        #expect(reloaded.history.map(\.id) == ["new", "another"])
        #expect(reloaded.favorites.map(\.id) == ["new", "old"])
        try reloaded.clearHistory()
        #expect(MusicLibrary(directory: libraryDirectory).history.isEmpty)
    }

    @Test func preservesUnreadableLibrary() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("library.json")
        let corrupt = Data("truncated library".utf8)
        try corrupt.write(to: file)
        let library = MusicLibrary(directory: directory)
        #expect(library.loadFailed)
        #expect(throws: PluginError.self) { try library.toggleFavorite(sample("a")) }
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func localPlaybackRecordsHistoryThenAdvancesAndStops() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("silence.caf")
        try writeSilentTrack(to: audio)
        let first = sample("first")
        let second = sample("second")
        var started: [String] = []
        let playback = MusicPlayback(resolve: { _ in audio }, didStart: { started.append($0.id) })
        defer { playback.deactivate() }
        playback.play([first, second], startingAt: first.id)
        await waitUntil { started == [first.id, second.id] }
        #expect(started == ["first", "second"])
        #expect(playback.track == second)
        playback.deactivate()
        playback.toggle()
        playback.play([first], startingAt: first.id)
        #expect(playback.phase == .idle)
        #expect(playback.track == nil)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("untitled-music-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func waitUntil(_ isReady: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(6)
        while !isReady(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(30)) }
    }

    private func sample(_ id: String) -> UntitledFeatureMusic.MusicTrack {
        UntitledFeatureMusic.MusicTrack(id: id, title: id, artist: "Artist", duration: 1)
    }

    private func writeSilentTrack(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?.pointee)
        samples.update(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}
