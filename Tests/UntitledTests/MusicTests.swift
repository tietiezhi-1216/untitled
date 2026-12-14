import AVFoundation
import Foundation
import Testing
@testable import UntitledCore
@testable import UntitledFeatureMusic

@Suite(.serialized)
@MainActor
struct MusicTests {
    @Test func searchOnlyUsesPublicPlayableTracks() throws {
        let payload = Data(#"""
        {"data":[
          {"id":"broken","title":"Incomplete","duration":120,"user":null,"is_stream_gated":false,"is_available":true},
          {"id":"a1","title":"Sample","duration":120,"user":{"name":"Artist"},"permalink":"/artist/sample","is_stream_gated":false,"is_available":true},
          {"id":"a1","title":"Duplicate","duration":120,"user":{"name":"Artist"},"is_stream_gated":false,"is_available":true},
          {"id":"b2","title":"Gated","duration":120,"user":{"name":"Artist"},"is_stream_gated":true,"is_available":true},
          {"id":"c3","title":"Gone","duration":120,"user":{"name":"Artist"},"is_stream_gated":false,"is_available":false},
          {"id":"d4","title":"Unlisted","duration":120,"user":{"name":"Artist"},"is_stream_gated":false,"is_available":true,"is_unlisted":true},
          {"id":"../e5","title":"Invalid","duration":120,"user":{"name":"Artist"},"is_stream_gated":false,"is_available":true}
        ]}
        """#.utf8)
        let tracks = try AudiusMusicSource.decodeTracks(payload)
        let track = try #require(tracks.first)
        #expect(tracks.map(\.id) == ["a1"])
        #expect(track.sourcePage?.absoluteString == "https://audius.co/artist/sample")
        #expect(AudiusMusicSource.streamURL(for: track)?.path == "/v1/tracks/a1/stream")
        let searchURL = AudiusMusicSource.searchURL("音乐 A+B & C")
        let query = URLComponents(url: searchURL, resolvingAgainstBaseURL: false)
        #expect(query?.queryItems?.first?.value == "音乐 A+B & C")
        #expect(query?.percentEncodedQuery?.contains("A%2BB") == true)
    }

    @Test func playlistEditsPersistAndUnreadableFileIsPreserved() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Preferences/music-playlists.json")
        let library = MusicLibrary(file: file)
        let track = sample("a1")
        let id = try library.create(named: " 夜听 ", adding: track)
        try library.add(track, to: id)
        #expect(library.playlists.first?.tracks == [track])
        #expect(throws: PluginError.self) { try library.create(named: "夜听") }
        try library.rename(id, to: "晚间歌单")

        let reloaded = MusicLibrary(file: file)
        #expect(reloaded.playlists.first?.name == "晚间歌单")
        #expect(reloaded.playlists.first?.tracks == [track])
        try reloaded.remove(track, from: id)
        #expect(MusicLibrary(file: file).playlists.first?.tracks.isEmpty == true)
        try reloaded.delete(id)
        #expect(MusicLibrary(file: file).playlists.isEmpty)

        let corrupt = Data("truncated playlist".utf8)
        try corrupt.write(to: file, options: .atomic)
        let unreadable = MusicLibrary(file: file)
        #expect(unreadable.loadFailed)
        #expect(throws: PluginError.self) { try unreadable.create(named: "Keep existing data") }
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func replacedSearchAndStoppedWorkspaceDiscardLateResults() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (requests, requested) = AsyncStream<String>.makeStream()
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer {
            requested.finish()
            release.finish()
        }
        let model = MusicModel(libraryFile: directory.appendingPathComponent("playlists.json")) { query in
            requested.yield(query)
            if query != "new" {
                for await _ in waiting { break }
            }
            return [UntitledFeatureMusic.MusicTrack(id: query, title: query, artist: "Artist", duration: 120, permalink: nil)]
        }
        var events = requests.makeAsyncIterator()
        model.query = "old"
        model.search()
        #expect(await events.next() == "old")
        model.query = "new"
        model.search()
        #expect(await events.next() == "new")
        await waitUntil { model.searchState == .results([sample("new")]) }
        #expect(model.searchState == .results([sample("new")]))

        model.query = "in-flight"
        model.search()
        #expect(await events.next() == "in-flight")
        model.deactivate()
        model.search()
        await Task.yield()
        #expect(model.searchState == .idle)
    }

    @Test func audioQueueAdvancesAndDisableReleasesPlayback() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("silence.caf")
        try writeSilentTrack(to: audio)
        let playback = MusicPlayback(streamURL: { _ in audio })
        defer { playback.deactivate() }
        let first = sample("first")
        let second = sample("second")
        playback.play([first, second], startingAt: first.id)
        await waitUntil { playback.track?.id == second.id }
        #expect(playback.track == second)
        #expect(playback.hasPrevious)
        #expect(!playback.hasNext)
        playback.deactivate()
        playback.toggle()
        playback.play([first], startingAt: first.id)
        #expect(playback.phase == .idle)
        #expect(playback.track == nil)
        #expect(!playback.hasPrevious)
    }

    @Test func disablingMusicThroughTheHostDropsItsWorkspaceAndKeepsPlaylists() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let feature = MusicFeature()
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([feature]),
            directory: directory,
            permissions: HostPermissionCenter(drivers: []),
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )
        #expect(feature.workspace(in: store) == nil)
        store.setEnabled(.music, true)
        let model = try #require(feature.workspace(in: store))
        _ = try model.library.create(named: "晚间歌单")
        let unavailableTrack = sample("bad/id")
        model.playback.play([unavailableTrack], startingAt: unavailableTrack.id)
        #expect(model.playback.phase == .failed)

        store.setEnabled(.music, false)
        #expect(model.playback.track == nil)
        #expect(feature.workspace(in: store) == nil)
        store.setEnabled(.music, true)
        let reopened = try #require(feature.workspace(in: store))
        #expect(reopened !== model)
        #expect(reopened.library.playlists.first?.name == "晚间歌单")
        #expect(await store.prepareForQuit())
        #expect(feature.workspace(in: store) == nil)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("untitled-music-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func waitUntil(_ isReady: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !isReady(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    private func sample(_ id: String) -> UntitledFeatureMusic.MusicTrack {
        UntitledFeatureMusic.MusicTrack(id: id, title: id, artist: "Artist", duration: 120, permalink: nil)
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
