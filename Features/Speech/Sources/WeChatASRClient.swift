import Foundation
import UntitledCore

/// Runs Opus encoding, encryption, Snappy compression, handshake, and HTTP/WS I/O
/// completely off the main actor so HUD animations stay responsive.
private actor WeChatASRWorker {
    private let pool: WeChatASRStandbyPool
    private let finalizationIdleTimeout: Duration
    private var finalizationDeadline = ContinuousClock.now

    private var transport: (any WeChatASRTransport)?
    private var channel: WeChatNotifyChannel?
    private var checkedOut = false
    private var usedStandbyChannel = false
    private var reconnectedStandbyOnce = false
    private var credentialsInvalidated = false
    private var transportFailed = false

    private var connectTask: Task<(WeChatBootstrapCredentials, WeChatNotifyChannel, Bool), Error>?
    private var reconnectTask: Task<Void, Never>?
    private var uploader: Task<Void, Never>?
    private var encoder: WeChatOpusEncoder?

    private var credentials: WeChatBootstrapCredentials?
    private var voiceID = ""
    private var state = WeChatTranscriptState()

    private var pendingFrames: [Data] = []
    private var pendingBytes = 0
    private var inputEnded = false
    private var uploadWaiter: CheckedContinuation<Void, Never>?

    private var sequence: UInt64 = 0
    private var totalBytesSent: UInt64 = 0
    private var finishing = false
    private var closed = false
    private var failureReason: Error?
    private var stateWaiter: CheckedContinuation<Void, Never>?

    private var onTranscript: (@Sendable (String) -> Void)?
    private var onRecognitionProgress: (@Sendable () -> Void)?
    private var onFailure: (@Sendable (Error) -> Void)?

    init(pool: WeChatASRStandbyPool, finalizationIdleTimeout: Duration) {
        self.pool = pool
        self.finalizationIdleTimeout = finalizationIdleTimeout
    }

    func start(
        onTranscript: @escaping @Sendable (String) -> Void,
        onRecognitionProgress: @escaping @Sendable () -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws {
        guard !checkedOut, !closed else { throw CancellationError() }
        self.onTranscript = onTranscript
        self.onRecognitionProgress = onRecognitionProgress
        self.onFailure = onFailure

        do {
            let encoder = try WeChatOpusEncoder()
            self.encoder = encoder

            let resources = try await pool.checkout()
            checkedOut = true
            transport = resources.transport

            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }

            let activePool = pool
            let activeTransport = resources.transport
            let cachedCredentials = resources.credentials
            let standbyChannel = resources.standbyChannel

            let task = Task<(WeChatBootstrapCredentials, WeChatNotifyChannel, Bool), Error> { [weak self] in
                if let standby = standbyChannel, let creds = cachedCredentials {
                    let attached = await standby.attach(
                        onMessage: { [weak self] frameData in
                            Task { await self?.handleNotifyFrame(frameData) }
                        },
                        onError: { [weak self, standby] error in
                            Task { await self?.handleChannelError(error, failedChannel: standby) }
                        }
                    )
                    if attached {
                        return (creds, standby, true)
                    }
                    await standby.close()
                }

                var activeCredentials: WeChatBootstrapCredentials
                var usedCached = false
                if let creds = cachedCredentials {
                    activeCredentials = creds
                    usedCached = true
                } else {
                    activeCredentials = try await activePool.bootstrap(using: activeTransport)
                }

                try Task.checkCancellation()

                var openedChannel: WeChatNotifyChannel
                do {
                    openedChannel = try await activePool.openNotifyChannel(
                        credentials: activeCredentials,
                        using: activeTransport
                    )
                } catch {
                    guard usedCached, !Task.isCancelled else { throw error }
                    activeCredentials = try await activePool.bootstrap(using: activeTransport)
                    try Task.checkCancellation()
                    openedChannel = try await activePool.openNotifyChannel(
                        credentials: activeCredentials,
                        using: activeTransport
                    )
                }

                let attached = await openedChannel.attach(
                    onMessage: { [weak self] frameData in
                        Task { await self?.handleNotifyFrame(frameData) }
                    },
                    onError: { [weak self, openedChannel] error in
                        Task { await self?.handleChannelError(error, failedChannel: openedChannel) }
                    }
                )
                guard attached else {
                    await openedChannel.close()
                    throw WeChatASRStandbyPool.serviceError
                }
                return (activeCredentials, openedChannel, false)
            }
            connectTask = task

            let (activeCredentials, activeChannel, fromStandby) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            connectTask = nil

            try Task.checkCancellation()
            guard !closed else {
                await activeChannel.close()
                throw CancellationError()
            }

            self.credentials = activeCredentials
            self.channel = activeChannel
            self.usedStandbyChannel = fromStandby
            self.reconnectedStandbyOnce = false
            self.voiceID = activeCredentials.newVoiceID()
            self.state = WeChatTranscriptState()
            self.pendingFrames = []
            self.pendingBytes = 0
            self.inputEnded = false
            self.sequence = 0
            self.totalBytesSent = 0
            self.finishing = false
            self.failureReason = nil

            startUploader()
        } catch {
            connectTask?.cancel()
            connectTask = nil
            let isCancellation = error is CancellationError || Task.isCancelled || closed
            await shutdown(
                invalidateCredentials: !isCancellation,
                transportFailed: !isCancellation,
                credentialsToReturn: isCancellation ? credentials : nil
            )
            throw Self.mapError(error)
        }
    }

    func enqueue(_ pcm: Data) throws {
        if let failureReason { throw failureReason }
        guard !closed, !finishing, let encoder, !pcm.isEmpty else {
            if closed || Task.isCancelled { throw CancellationError() }
            return
        }
        let encodedFrames = try encoder.encode(pcm)
        guard !encodedFrames.isEmpty else { return }

        let addedBytes = encodedFrames.reduce(0) { $0 + $1.count }
        guard pendingBytes + addedBytes <= DoubaoASRLimits.preconnectAudioBytes else {
            let overflow = PluginError.network("微信听写发送缓冲超过上限，请检查网络连接。")
            fail(overflow, invalidateCredentials: false, transportFailed: false)
            throw overflow
        }
        pendingFrames.append(contentsOf: encodedFrames)
        pendingBytes += addedBytes
        wakeUploader()
    }

    func finish() async throws -> String {
        if let failureReason { throw failureReason }
        guard !closed, !finishing, let encoder else {
            throw CancellationError()
        }
        finishing = true
        defer { wakeWaiter() }

        do {
            let tailFrames = try encoder.finish()
            if !tailFrames.isEmpty {
                pendingFrames.append(contentsOf: tailFrames)
                pendingBytes += tailFrames.reduce(0) { $0 + $1.count }
            }
            inputEnded = true
            wakeUploader()

            if let uploader {
                await uploader.value
            }
            if let failureReason { throw failureReason }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }

            if totalBytesSent == 0 {
                let text = try state.finalText(afterFinish: true, hadAudio: false)
                let saved = credentials
                await shutdown(invalidateCredentials: false, transportFailed: false, credentialsToReturn: saved)
                return text
            }

            let clock = ContinuousClock()
            finalizationDeadline = clock.now + finalizationIdleTimeout
            var nextPoll = clock.now + .milliseconds(state.packetIntervalMs)

            while !closed && !Task.isCancelled {
                if let failureReason { throw failureReason }
                if state.isTerminal {
                    let final = try state.finalText(afterFinish: true, hadAudio: true)
                    let saved = credentials
                    await shutdown(invalidateCredentials: false, transportFailed: false, credentialsToReturn: saved)
                    return final
                }
                let now = clock.now
                if now >= finalizationDeadline {
                    throw PluginError.network("微信定稿持续无进展，等待超时。")
                }
                if now >= nextPoll {
                    // A poll can time out while the independent push channel keeps receiving results.
                    do { try await sendEndPoll() }
                    catch let error as URLError where error.code == .timedOut { }
                    nextPoll = clock.now + .milliseconds(state.packetIntervalMs)
                    continue
                }
                try await waitForStateChange(until: min(nextPoll, finalizationDeadline))
            }
            throw failureReason ?? CancellationError()
        } catch {
            let isCancellation = error is CancellationError || Task.isCancelled || closed
            await shutdown(
                invalidateCredentials: !isCancellation && credentialsInvalidated,
                transportFailed: !isCancellation && transportFailed,
                credentialsToReturn: (isCancellation || !credentialsInvalidated) ? credentials : nil
            )
            throw Self.mapError(error)
        }
    }

    func cancel() async {
        let shouldInvalidate = credentialsInvalidated
        let didTransportFail = transportFailed
        let saved = shouldInvalidate ? nil : credentials
        await shutdown(
            invalidateCredentials: shouldInvalidate,
            transportFailed: didTransportFail,
            credentialsToReturn: saved
        )
    }

    // MARK: - Upload Loop

    private func startUploader() {
        uploader = Task { [weak self] in
            guard let self else { return }
            await self.runUploadLoop()
        }
    }

    private func runUploadLoop() async {
        let clock = ContinuousClock()
        var packetBuffer = WeChatOpusEncoder.streamHeader
        var hasAudioInPacket = false
        var hasSentPacket = false
        var nextAllowedSendAt: ContinuousClock.Instant?

        do {
            while !closed && !Task.isCancelled {
                drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)

                if hasAudioInPacket {
                    let limitReached = packetBuffer.count >= state.packetLimit
                    let flushingEnd = inputEnded && pendingFrames.isEmpty
                    let now = clock.now
                    let intervalElapsed = nextAllowedSendAt.map { now >= $0 } ?? false

                    if flushingEnd {
                        let payload = packetBuffer
                        packetBuffer = Data()
                        hasAudioInPacket = false
                        hasSentPacket = true
                        nextAllowedSendAt = clock.now + .milliseconds(state.packetIntervalMs)
                        try await flush(payload: payload, isEnd: true)
                        break
                    } else if !hasSentPacket || limitReached || intervalElapsed {
                        if hasSentPacket, let targetSendAt = nextAllowedSendAt, now < targetSendAt {
                            try await clock.sleep(for: targetSendAt - now)
                            try Task.checkCancellation()
                            guard !closed else { return }
                            drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)
                        }
                        let sendAsEnd = inputEnded && pendingFrames.isEmpty
                        let payload = packetBuffer
                        packetBuffer = Data()
                        hasAudioInPacket = false
                        hasSentPacket = true
                        // Measure next packet interval from request start rather than response end
                        // so HTTPS RTT does not stack onto every chunk interval.
                        let sendStartedAt = clock.now
                        try await flush(payload: payload, isEnd: sendAsEnd)
                        nextAllowedSendAt = sendStartedAt + .milliseconds(state.packetIntervalMs)
                        if sendAsEnd { break }
                    } else {
                        try await waitUploadWake(until: nextAllowedSendAt)
                    }
                } else if inputEnded && pendingFrames.isEmpty {
                    if totalBytesSent > 0 {
                        try await flush(payload: Data(), isEnd: true)
                    }
                    break
                } else {
                    try await waitUploadWake(until: nil)
                }
            }
        } catch {
            guard !Task.isCancelled, !closed else { return }
            fail(Self.mapError(error), invalidateCredentials: credentialsInvalidated, transportFailed: transportFailed)
        }
    }

    private func drainPendingFrames(into packetBuffer: inout Data, hasAudioInPacket: inout Bool) {
        var index = 0
        while index < pendingFrames.count {
            let frame = pendingFrames[index]
            if hasAudioInPacket && packetBuffer.count + frame.count > state.packetLimit {
                break
            }
            packetBuffer.append(frame)
            pendingBytes = max(0, pendingBytes - frame.count)
            hasAudioInPacket = true
            index += 1
        }
        if index > 0 {
            pendingFrames.removeFirst(index)
        }
    }

    private func flush(payload: Data, isEnd: Bool) async throws {
        sequence += 1
        let packetSeq = sequence
        totalBytesSent += UInt64(payload.count)
        if isEnd {
            state.markEndSent(sequence: packetSeq)
        }
        try await postAudioPacket(chunk: payload, sequence: packetSeq, isEnd: isEnd)
        noteFinalizationProgress()
    }

    private func sendEndPoll() async throws {
        if state.endSequence == nil {
            state.markEndSent(sequence: sequence)
        }
        try await postAudioPacket(chunk: Data(), sequence: 0, isEnd: true)
    }

    private func waitUploadWake(until deadline: ContinuousClock.Instant?) async throws {
        if closed || Task.isCancelled { throw CancellationError() }
        if !pendingFrames.isEmpty || inputEnded { return }

        var timer: Task<Void, Never>?
        if let deadline {
            timer = Task { [weak self] in
                do {
                    try await ContinuousClock().sleep(until: deadline)
                    guard !Task.isCancelled else { return }
                    await self?.wakeUploader()
                } catch {
                    return
                }
            }
        }
        defer { timer?.cancel() }

        await withCheckedContinuation { continuation in
            guard !closed, pendingFrames.isEmpty, !inputEnded else {
                continuation.resume()
                return
            }
            uploadWaiter?.resume()
            uploadWaiter = continuation
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }

    private func wakeUploader() {
        let waiter = uploadWaiter
        uploadWaiter = nil
        waiter?.resume()
    }

    // MARK: - HTTP & Notify Channel I/O

    private func postAudioPacket(chunk: Data, sequence: UInt64, isEnd: Bool) async throws {
        guard !closed, var activeCredentials = credentials, let activeTransport = transport else {
            throw CancellationError()
        }
        let taskID = activeCredentials.nextTaskID()
        credentials = activeCredentials

        let request = try WeChatASRProtocol.buildRecognizeHTTPRequest(
            credentials: activeCredentials,
            voiceID: voiceID,
            chunk: chunk,
            sequence: sequence,
            isEnd: isEnd,
            totalBytes: totalBytesSent,
            taskID: taskID
        )
        let data: Data
        let statusCode: Int
        do {
            (data, statusCode) = try await activeTransport.performHTTP(request)
        } catch {
            if !(error is CancellationError) && !Task.isCancelled {
                transportFailed = true
            }
            throw error
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard statusCode == 200 else {
            credentialsInvalidated = true
            throw WeChatASRStandbyPool.serviceError
        }
        guard !data.isEmpty else { return }
        let plain: Data
        do {
            plain = try WeChatAES.decrypt(data, key: activeCredentials.scene2AESKey)
        } catch {
            credentialsInvalidated = true
            throw error
        }
        if let parsed = try WeChatASRProtocol.parseRecognizeResponse(plain) {
            try accept(parsed)
        }
    }

    private func handleNotifyFrame(_ frameData: Data) {
        guard !closed, let activeCredentials = credentials else { return }
        do {
            let keys = [activeCredentials.scene2AESKey, activeCredentials.scene1AESKey]
            if let parsed = try WeChatASRProtocol.parseNotifyPush(frameData, aesKeys: keys) {
                try accept(parsed)
            }
        } catch {
            fail(Self.mapError(error), invalidateCredentials: true, transportFailed: false)
        }
    }

    private func handleChannelError(_ error: Error, failedChannel: WeChatNotifyChannel) {
        guard !closed, !finishing, channel === failedChannel else { return }
        channel = nil

        if usedStandbyChannel && !reconnectedStandbyOnce {
            reconnectedStandbyOnce = true
            reconnectTask?.cancel()
            reconnectTask = Task { [weak self] in
                await self?.recoverStandbyChannel(originalError: error)
            }
            return
        }

        fail(Self.mapError(error), invalidateCredentials: true, transportFailed: true)
    }

    private func recoverStandbyChannel(originalError: Error) async {
        guard !closed, !finishing, let activeTransport = transport, let activeCredentials = credentials else {
            return
        }
        do {
            let refreshedChannel: WeChatNotifyChannel
            do {
                refreshedChannel = try await pool.openNotifyChannel(
                    credentials: activeCredentials,
                    using: activeTransport
                )
            } catch {
                guard totalBytesSent == 0, !closed, !finishing, !Task.isCancelled else { throw error }
                let freshCreds = try await pool.bootstrap(using: activeTransport)
                try Task.checkCancellation()
                guard !closed, !finishing else { return }
                refreshedChannel = try await pool.openNotifyChannel(
                    credentials: freshCreds,
                    using: activeTransport
                )
                credentials = freshCreds
                voiceID = freshCreds.newVoiceID()
            }

            guard !closed, !finishing else {
                await refreshedChannel.close()
                return
            }
            let attached = await refreshedChannel.attach(
                onMessage: { [weak self] frameData in
                    Task { await self?.handleNotifyFrame(frameData) }
                },
                onError: { [weak self, refreshedChannel] error in
                    Task { await self?.handleChannelError(error, failedChannel: refreshedChannel) }
                }
            )
            if attached {
                self.channel = refreshedChannel
            } else {
                await refreshedChannel.close()
                fail(Self.mapError(originalError), invalidateCredentials: true, transportFailed: true)
            }
        } catch {
            guard !closed, !finishing, !Task.isCancelled else { return }
            fail(Self.mapError(error), invalidateCredentials: true, transportFailed: true)
        }
    }

    private func accept(_ response: WeChatRecognizeResponse) throws {
        let priorRevision = state.recognitionRevision
        let changed = try state.accept(response, voiceID: voiceID)
        if state.recognitionRevision != priorRevision {
            noteFinalizationProgress()
            wakeWaiter()
        }
        if changed, !state.currentText.isEmpty {
            onTranscript?(state.currentText)
        }
    }

    private func noteFinalizationProgress() {
        guard finishing else { return }
        finalizationDeadline = ContinuousClock.now + finalizationIdleTimeout
        onRecognitionProgress?()
    }

    private func waitForStateChange(until deadline: ContinuousClock.Instant) async throws {
        if state.isTerminal || closed || failureReason != nil { return }
        let timer = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
                guard !Task.isCancelled else { return }
                await self?.wakeWaiter()
            } catch {
                return
            }
        }
        defer { timer.cancel() }
        await withCheckedContinuation { continuation in
            guard !closed, !state.isTerminal, failureReason == nil else {
                continuation.resume()
                return
            }
            stateWaiter?.resume()
            stateWaiter = continuation
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }

    private func wakeWaiter() {
        let waiter = stateWaiter
        stateWaiter = nil
        waiter?.resume()
    }

    private func fail(_ error: Error, invalidateCredentials: Bool, transportFailed: Bool) {
        guard !closed else { return }
        self.credentialsInvalidated = self.credentialsInvalidated || invalidateCredentials
        self.transportFailed = self.transportFailed || transportFailed
        failureReason = error
        let callback = onFailure
        let saved = self.credentialsInvalidated ? nil : credentials
        Task {
            await self.shutdown(
                invalidateCredentials: self.credentialsInvalidated,
                transportFailed: self.transportFailed,
                credentialsToReturn: saved
            )
            callback?(error)
        }
    }

    private func shutdown(
        invalidateCredentials: Bool,
        transportFailed: Bool,
        credentialsToReturn: WeChatBootstrapCredentials?
    ) async {
        guard !closed else { return }
        closed = true

        connectTask?.cancel()
        connectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        uploader?.cancel()
        uploader = nil

        let activeChannel = channel
        channel = nil
        await activeChannel?.close()

        encoder?.close()
        encoder = nil
        pendingFrames.removeAll(keepingCapacity: false)
        pendingBytes = 0
        credentials = nil
        transport = nil
        onTranscript = nil
        onRecognitionProgress = nil
        onFailure = nil
        wakeUploader()
        wakeWaiter()

        if checkedOut {
            checkedOut = false
            await pool.release(
                credentials: invalidateCredentials ? nil : credentialsToReturn,
                invalidateCredentials: invalidateCredentials,
                transportFailed: transportFailed
            )
        }
    }

    private static func mapError(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled {
            return CancellationError()
        }
        if let pluginError = error as? PluginError {
            return pluginError
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription,
           description.contains("检查网络") {
            return PluginError.network(description)
        }
        return WeChatASRStandbyPool.serviceError
    }
}

/// Main-actor facade for WeChat dictation; all encoding, crypto, and network work runs in `WeChatASRWorker`.
@MainActor final class WeChatASRClient: DictationSpeechSession {
    var onTranscript: ((String) -> Void)?
    var onRecognitionProgress: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private let worker: WeChatASRWorker
    private var started = false
    private var closed = false
    private var failureReason: Error?

    init(pool: WeChatASRStandbyPool = .shared, finalizationIdleTimeout: Duration = .seconds(18)) {
        self.worker = WeChatASRWorker(pool: pool, finalizationIdleTimeout: finalizationIdleTimeout)
    }

    isolated deinit {
        cancel()
    }

    func start() async throws {
        guard !started, !closed else { throw CancellationError() }
        started = true
        do {
            try await worker.start(
                onTranscript: { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed else { return }
                        self.onTranscript?(text)
                    }
                },
                onRecognitionProgress: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.onRecognitionProgress?()
                    }
                },
                onFailure: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed else { return }
                        self.failureReason = error
                        let callback = self.onFailure
                        self.cleanupCallbacksAndState()
                        callback?(error)
                    }
                }
            )
            if closed {
                let activeWorker = worker
                await activeWorker.cancel()
                throw CancellationError()
            }
        } catch {
            cleanupCallbacksAndState()
            throw error
        }
    }

    func send(_ pcm: Data) async throws {
        if let failureReason { throw failureReason }
        guard !closed else { throw CancellationError() }
        do {
            try await worker.enqueue(pcm)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            failureReason = error
            cleanupCallbacksAndState()
            throw error
        }
    }

    func finish() async throws -> String {
        if let failureReason { throw failureReason }
        guard !closed else { throw CancellationError() }
        do {
            let text = try await worker.finish()
            cleanupCallbacksAndState()
            return text
        } catch {
            cleanupCallbacksAndState()
            throw error
        }
    }

    func cancel() {
        guard !closed else { return }
        cleanupCallbacksAndState()
        let activeWorker = worker
        Task { await activeWorker.cancel() }
    }

    private func cleanupCallbacksAndState() {
        closed = true
        onTranscript = nil
        onRecognitionProgress = nil
        onFailure = nil
    }
}
