import AVFoundation
import Combine
import Observation

@MainActor @Observable
final class MusicPlayback {
    enum Phase: Equatable { case idle, buffering, playing, paused, finished, failed }

    private(set) var phase: Phase = .idle
    private(set) var track: MusicTrack?
    private(set) var elapsed = 0.0
    private(set) var duration = 0.0

    private var queue: [MusicTrack] = []
    private var index: Int?
    private(set) var failureMessage: String?
    @ObservationIgnored private let resolve: @MainActor (MusicTrack) async throws -> URL
    @ObservationIgnored private let didStart: (MusicTrack) -> Void
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var recordedStart = false
    @ObservationIgnored private var active = true
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [AnyCancellable] = []
    @ObservationIgnored private var playbackID = UUID()

    init(resolve: @escaping @MainActor (MusicTrack) async throws -> URL, didStart: @escaping (MusicTrack) -> Void = { _ in }) {
        self.resolve = resolve
        self.didStart = didStart
    }

    var isTryingToPlay: Bool { phase == .playing || phase == .buffering }
    var hasPrevious: Bool { index.map { $0 > 0 } ?? false }
    var hasNext: Bool { index.map { $0 + 1 < queue.count } ?? false }
    var canSeek: Bool { duration > 0 && (phase == .playing || phase == .paused) }

    func matchesQueue(_ tracks: [MusicTrack]) -> Bool { queue == tracks }

    func play(_ tracks: [MusicTrack], startingAt id: String) {
        guard active, let start = tracks.firstIndex(where: { $0.id == id }) else { return }
        queue = tracks
        startTrack(at: start)
    }

    func toggle() {
        guard active, let index else { return }
        guard let player else {
            if phase == .buffering {
                releasePlayer()
                phase = .paused
            } else {
                startTrack(at: index)
            }
            return
        }
        if isTryingToPlay {
            phase = .paused
            player.pause()
        } else {
            phase = .buffering
            player.play()
        }
    }

    func skip(_ offset: Int) {
        guard active, let index, queue.indices.contains(index + offset) else { return }
        startTrack(at: index + offset)
    }

    func seek(to seconds: Double) {
        guard active, canSeek, let player, seconds.isFinite else { return }
        let time = min(max(0, seconds), duration)
        elapsed = time
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
    }

    func deactivate() {
        active = false
        stop()
    }

    func stop() {
        releasePlayer()
        index = nil
        queue = []
        track = nil
        elapsed = 0
        duration = 0
        failureMessage = nil
        phase = .idle
    }

    private func startTrack(at index: Int) {
        releasePlayer()
        let track = queue[index]
        self.index = index
        self.track = track
        elapsed = 0
        duration = Double(track.duration)
        failureMessage = nil
        phase = .buffering
        recordedStart = false
        let id = playbackID
        loadTask = Task { [weak self, resolve] in
            do {
                let url = try await resolve(track)
                guard let self, playbackID == id, !Task.isCancelled else { return }
                loadTask = nil
                startPlayer(url)
            } catch {
                guard let self, playbackID == id, !Task.isCancelled else { return }
                failPlayback(error.localizedDescription)
            }
        }
    }

    private func startPlayer(_ url: URL) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 15
        let player = AVPlayer(playerItem: item)
        self.player = player
        phase = .buffering
        observe(player, item: item)
        player.play()
    }

    private func observe(_ player: AVPlayer, item: AVPlayerItem) {
        let id = playbackID
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playbackID == id else { return }
                let seconds = time.seconds
                if let actualDuration = self.player?.currentItem?.duration.seconds,
                   actualDuration.isFinite, actualDuration > 0 {
                    self.duration = actualDuration
                }
                if seconds.isFinite, seconds >= 0 { self.elapsed = seconds }
            }
        }

        observers.append(player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, playbackID == id, isTryingToPlay else { return }
                phase = status == .playing ? .playing : .buffering
                if status == .playing, let track, !recordedStart {
                    recordedStart = true
                    didStart(track)
                }
            })
        observers.append(player.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, playbackID == id, status == .failed else { return }
                failPlayback()
            })
        observers.append(item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, playbackID == id, status == .failed else { return }
                failPlayback()
            })
        observers.append(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, playbackID == id else { return }
                if hasNext {
                    skip(1)
                } else {
                    releasePlayer()
                    elapsed = duration
                    phase = .finished
                }
            })
        observers.append(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, playbackID == id else { return }
                failPlayback()
            })
    }

    private func failPlayback(_ message: String? = nil) {
        releasePlayer()
        failureMessage = message
        phase = .failed
    }

    private func releasePlayer() {
        playbackID = UUID()
        loadTask?.cancel()
        loadTask = nil
        observers.removeAll()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}
