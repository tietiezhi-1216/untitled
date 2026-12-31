import AVFoundation
import Combine
import Observation
import UntitledCore

@MainActor @Observable
final class MusicPlayback {
    enum Phase: Equatable { case idle, buffering, playing, paused, finished, failed }

    enum Mode: String, CaseIterable, Sendable {
        case sequence, repeatAll, repeatOne, shuffle

        var next: Self {
            switch self {
            case .sequence: .repeatAll
            case .repeatAll: .repeatOne
            case .repeatOne: .shuffle
            case .shuffle: .sequence
            }
        }

        var symbol: String {
            switch self {
            case .sequence: "arrow.right.to.line"
            case .repeatAll: "repeat"
            case .repeatOne: "repeat.1"
            case .shuffle: "shuffle"
            }
        }

        var title: String {
            switch self {
            case .sequence: "顺序播放"
            case .repeatAll: "列表循环"
            case .repeatOne: "单曲循环"
            case .shuffle: "随机播放"
            }
        }
    }

    private static let maxConsecutiveAutoSkips = 5
    private static let bufferingStallTimeout: Duration = .seconds(18)
    private static let playbackProgressStallLimit: TimeInterval = 12

    private(set) var phase: Phase = .idle
    private(set) var track: MusicTrack?
    private(set) var elapsed = 0.0
    private(set) var duration = 0.0
    private(set) var mode: Mode = .sequence
    private(set) var failureMessage: String?
    private(set) var statusNote: String?
    private(set) var bufferingStatus: String?

    private var queue: [MusicTrack] = []
    private var index: Int?
    @ObservationIgnored private let resolve: @MainActor (MusicTrack, Bool, @escaping @MainActor (String) -> Void) async throws -> (url: URL, note: String?)
    @ObservationIgnored private let didStart: (MusicTrack) -> Void
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var autoSkipTask: Task<Void, Never>?
    @ObservationIgnored private var stallWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var lastProgressTime = Date.distantPast
    @ObservationIgnored private var lastObservedElapsed = -1.0
    @ObservationIgnored private var recordedStart = false
    @ObservationIgnored private var retriedCurrent = false
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private var pausedByAudioCapture = false
    @ObservationIgnored private var active = true
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [AnyCancellable] = []
    @ObservationIgnored private var captureObservers: [AnyCancellable] = []
    @ObservationIgnored private var playbackID = UUID()

    init(resolve: @escaping @MainActor (MusicTrack, Bool, @escaping @MainActor (String) -> Void) async throws -> (url: URL, note: String?),
         didStart: @escaping (MusicTrack) -> Void = { _ in }) {
        self.resolve = resolve
        self.didStart = didStart
        observeAudioCaptureCoordination()
    }

    var isTryingToPlay: Bool { phase == .playing || phase == .buffering }
    var hasPrevious: Bool { index.map { $0 > 0 || (mode == .repeatAll && queue.count > 1) } ?? false }
    var hasNext: Bool { nextIndex(for: index) != nil }
    var canSeek: Bool { duration > 0 && (phase == .playing || phase == .paused) }

    func matchesQueue(_ tracks: [MusicTrack]) -> Bool { queue == tracks }

    func cycleMode() { mode = mode.next }

    func play(_ tracks: [MusicTrack], startingAt id: String) {
        guard active, let start = tracks.firstIndex(where: { $0.id == id }) else { return }
        pausedByAudioCapture = false
        queue = tracks
        consecutiveFailures = 0
        startTrack(at: start, forceRefresh: false)
    }

    func toggle() {
        guard active, let index else { return }
        pausedByAudioCapture = false
        guard let player else {
            if phase == .buffering {
                releasePlayer()
                phase = .paused
            } else {
                consecutiveFailures = 0
                startTrack(at: index, forceRefresh: phase == .failed)
            }
            return
        }
        if isTryingToPlay {
            cancelStallWatchdog()
            bufferingStatus = nil
            phase = .paused
            player.pause()
        } else {
            bufferingStatus = "正在缓冲音频…"
            phase = .buffering
            armBufferingWatchdog(id: playbackID)
            player.play()
        }
    }

    func skip(_ offset: Int) {
        guard active, let index, !queue.isEmpty else { return }
        pausedByAudioCapture = false
        consecutiveFailures = 0
        if offset > 0 {
            if let next = nextIndex(for: index, manual: true) {
                startTrack(at: next, forceRefresh: false)
            }
        } else if offset < 0 {
            let target = index > 0 ? index - 1 : (mode == .repeatAll ? queue.count - 1 : index)
            if target != index {
                startTrack(at: target, forceRefresh: false)
            }
        }
    }

    func seek(to seconds: Double) {
        guard active, canSeek, let player, seconds.isFinite else { return }
        let time = min(max(0, seconds), duration)
        elapsed = time
        lastObservedElapsed = time
        lastProgressTime = Date()
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
    }

    func deactivate() {
        active = false
        captureObservers.removeAll()
        stop()
    }

    func stop() {
        pausedByAudioCapture = false
        releasePlayer()
        index = nil
        queue = []
        track = nil
        elapsed = 0
        duration = 0
        failureMessage = nil
        statusNote = nil
        bufferingStatus = nil
        consecutiveFailures = 0
        phase = .idle
    }

    private func observeAudioCaptureCoordination() {
        captureObservers.append(
            NotificationCenter.default.publisher(for: .untitledAudioCaptureWillStart)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.suspendForAudioCapture()
                }
        )
        captureObservers.append(
            NotificationCenter.default.publisher(for: .untitledAudioCaptureDidEnd)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.resumeAfterAudioCapture()
                }
        )
    }

    private func suspendForAudioCapture() {
        guard active, isTryingToPlay else { return }
        pausedByAudioCapture = true
        if phase == .buffering || player == nil {
            // Tear down any in-flight/stalled AVPlayer AudioQueue immediately before mic capture starts.
            releasePlayer()
            bufferingStatus = nil
            phase = .paused
        } else {
            cancelStallWatchdog()
            bufferingStatus = nil
            phase = .paused
            player?.pause()
        }
    }

    private func resumeAfterAudioCapture() {
        guard active, pausedByAudioCapture else { return }
        pausedByAudioCapture = false
        guard phase == .paused, let index else { return }
        if let player {
            bufferingStatus = "正在缓冲音频…"
            phase = .buffering
            armBufferingWatchdog(id: playbackID)
            player.play()
        } else {
            startTrack(at: index, forceRefresh: false)
        }
    }

    private func startTrack(at index: Int, forceRefresh: Bool) {
        releasePlayer()
        let track = queue[index]
        self.index = index
        self.track = track
        elapsed = 0
        duration = Double(track.duration)
        failureMessage = nil
        statusNote = nil
        bufferingStatus = "正在解析播放地址…"
        phase = .buffering
        recordedStart = false
        retriedCurrent = forceRefresh
        let id = playbackID
        loadTask = Task { [weak self, resolve] in
            do {
                let resolved = try await resolve(track, forceRefresh) { [weak self] message in
                    guard let self, self.playbackID == id, self.phase == .buffering else { return }
                    self.bufferingStatus = message
                }
                guard let self, playbackID == id, !Task.isCancelled else { return }
                loadTask = nil
                statusNote = resolved.note
                bufferingStatus = "正在缓冲音频…"
                startPlayer(resolved.url)
            } catch {
                guard let self, playbackID == id, !Task.isCancelled else { return }
                handleFailure(error.localizedDescription, allowRefreshRetry: false)
            }
        }
    }

    private func startPlayer(_ url: URL) {
        // Avoid full-stream precise-timing scans on remote MP3s, which can trigger excessive
        // AudioToolbox packet-description reallocations on malformed streams.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10
        let player = AVPlayer(playerItem: item)
        self.player = player
        phase = .buffering
        lastObservedElapsed = -1
        lastProgressTime = Date()
        observe(player, item: item)
        armBufferingWatchdog(id: playbackID)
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
                if seconds.isFinite, seconds >= 0 {
                    self.elapsed = seconds
                    if abs(seconds - self.lastObservedElapsed) > 0.05 {
                        self.lastObservedElapsed = seconds
                        self.lastProgressTime = Date()
                    } else if self.phase == .playing,
                              Date().timeIntervalSince(self.lastProgressTime) >= Self.playbackProgressStallLimit {
                        self.handleFailure("音频解码长时间停滞，已释放播放器。", allowRefreshRetry: true)
                    }
                }
            }
        }

        observers.append(player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, playbackID == id, isTryingToPlay else { return }
                if status == .playing {
                    cancelStallWatchdog()
                    lastProgressTime = Date()
                    bufferingStatus = nil
                    phase = .playing
                    if let track, !recordedStart {
                        recordedStart = true
                        consecutiveFailures = 0
                        didStart(track)
                    }
                } else {
                    if bufferingStatus == nil { bufferingStatus = "正在缓冲音频…" }
                    phase = .buffering
                    armBufferingWatchdog(id: id)
                }
            })
        observers.append(player.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, playbackID == id, status == .failed else { return }
                handleFailure(player.error?.localizedDescription, allowRefreshRetry: true)
            })
        observers.append(item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, playbackID == id, status == .failed else { return }
                handleFailure(item.error?.localizedDescription, allowRefreshRetry: true)
            })
        observers.append(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, playbackID == id else { return }
                advanceAfterEnd()
            })
        observers.append(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, playbackID == id else { return }
                handleFailure(nil, allowRefreshRetry: true)
            })
    }

    private func armBufferingWatchdog(id: UUID) {
        cancelStallWatchdog()
        stallWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: Self.bufferingStallTimeout)
            guard !Task.isCancelled, let self, self.playbackID == id, self.phase == .buffering else { return }
            self.handleFailure("音频缓冲超时，已中止当前流。", allowRefreshRetry: true)
        }
    }

    private func cancelStallWatchdog() {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
    }

    private func advanceAfterEnd() {
        guard let current = index else { return }
        if mode == .repeatOne {
            startTrack(at: current, forceRefresh: false)
            return
        }
        if let next = nextIndex(for: current) {
            startTrack(at: next, forceRefresh: false)
        } else {
            releasePlayer()
            elapsed = duration
            phase = .finished
        }
    }

    private func handleFailure(_ message: String?, allowRefreshRetry: Bool) {
        if allowRefreshRetry, !retriedCurrent, let current = index {
            // URL may have expired or failed mid-stream; refresh once bypassing cache.
            startTrack(at: current, forceRefresh: true)
            return
        }
        releasePlayer()
        bufferingStatus = nil
        consecutiveFailures += 1
        let reason = message ?? "当前音源暂时无法播放这首歌。"
        if mode != .repeatOne,
           consecutiveFailures < Self.maxConsecutiveAutoSkips,
           let current = index,
           let next = nextIndex(for: current) {
            failureMessage = "\(reason) 即将跳到下一首…"
            phase = .failed
            let id = playbackID
            autoSkipTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, playbackID == id, !Task.isCancelled else { return }
                startTrack(at: next, forceRefresh: false)
            }
            return
        }
        failureMessage = reason
        phase = .failed
    }

    private func nextIndex(for current: Int?, manual: Bool = false) -> Int? {
        guard let current, !queue.isEmpty else { return nil }
        switch mode {
        case .sequence:
            return current + 1 < queue.count ? current + 1 : nil
        case .repeatAll:
            return queue.count > 1 ? (current + 1) % queue.count : (manual ? nil : current)
        case .repeatOne:
            return manual ? (current + 1 < queue.count ? current + 1 : nil) : current
        case .shuffle:
            guard queue.count > 1 else { return nil }
            var candidate = Int.random(in: 0..<queue.count)
            if candidate == current { candidate = (candidate + 1) % queue.count }
            return candidate
        }
    }

    private func releasePlayer() {
        playbackID = UUID()
        bufferingStatus = nil
        loadTask?.cancel()
        loadTask = nil
        autoSkipTask?.cancel()
        autoSkipTask = nil
        cancelStallWatchdog()
        observers.removeAll()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}
