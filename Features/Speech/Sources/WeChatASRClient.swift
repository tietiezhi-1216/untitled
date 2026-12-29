import Foundation
import UntitledCore

/// Runs Opus encoding, encryption, Snappy compression, handshake, and HTTP/WS I/O
/// completely off the main actor so HUD animations stay responsive.
private actor WeChatASRWorker {
    private let pool: WeChatASRStandbyPool
    private let finalizationIdleTimeout: Duration
    private let finalizationTotalTimeout: Duration
    private var finalizationDeadline = ContinuousClock.now

    private var transport: (any WeChatASRTransport)?
    private var channel: WeChatNotifyChannel?
    private var checkedOut = false
    private var usedStandbyChannel = false
    private var reconnectedStandbyOnce = false
    private var credentialsInvalidated = false
    private var transportFailed = false

    private var connectTask: Task<(WeChatBootstrapCredentials, WeChatNotifyChannel, Bool, Bool), Error>?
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
    private var inFlightUploads: [UInt64: Task<Void, Never>] = [:]
    private var uploadCapacityWaiter: CheckedContinuation<Void, Never>?
    private var smoothedUploadRTTMilliseconds: Double?

    private var sequence: UInt64 = 0
    private var totalBytesSent: UInt64 = 0
    private var finishing = false
    private var closed = false
    private var failureReason: Error?
    private var stateWaiter: CheckedContinuation<Void, Never>?

    private var onTranscript: (@Sendable (String) -> Void)?
    private var onRecognitionProgress: (@Sendable () -> Void)?
    private var onFailure: (@Sendable (Error) -> Void)?

    init(pool: WeChatASRStandbyPool, finalizationIdleTimeout: Duration, finalizationTotalTimeout: Duration) {
        self.pool = pool
        self.finalizationIdleTimeout = finalizationIdleTimeout
        self.finalizationTotalTimeout = finalizationTotalTimeout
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
            _ = try ensureEncoder()

            let resources = try await pool.checkout()
            checkedOut = true
            transport = resources.transport

            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }

            let activePool = pool
            let activeTransport = resources.transport
            let cachedCredentials = resources.credentials
            let standbyChannel = resources.standbyChannel

            let task = Task<(WeChatBootstrapCredentials, WeChatNotifyChannel, Bool, Bool), Error> { [weak self] in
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
                        return (creds, standby, true, false)
                    }
                    await standby.close()
                }

                var activeCredentials: WeChatBootstrapCredentials
                var usedCached = false
                var preparedFreshSession = false
                if let creds = cachedCredentials {
                    activeCredentials = creds
                    usedCached = true
                } else {
                    activeCredentials = try await activePool.bootstrap(using: activeTransport)
                    try Task.checkCancellation()
                    guard let self else { throw CancellationError() }
                    await self.prepareFreshSession(credentials: activeCredentials)
                    preparedFreshSession = true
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
                return (activeCredentials, openedChannel, false, preparedFreshSession)
            }
            connectTask = task

            let (activeCredentials, activeChannel, fromStandby, preparedFreshSession) = try await withTaskCancellationHandler {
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

            if preparedFreshSession {
                // Credentials, state, and the uploader were activated before openNotify
                // completed so buffered audio can upload while its ACK is still in flight.
                channel = activeChannel
            } else {
                configureSession(credentials: activeCredentials, channel: activeChannel, fromStandby: fromStandby)
                startUploader()
            }
        } catch {
            connectTask?.cancel()
            connectTask = nil
            // An upload already running during the fresh-session openNotify handshake may
            // fail first and close the worker; surface that failure instead of masking it
            // as a cancellation caused by the resulting shutdown.
            let recordedFailure = failureReason
            let isCancellation = recordedFailure == nil
                && (error is CancellationError || Task.isCancelled || closed)
            await shutdown(
                invalidateCredentials: !isCancellation,
                transportFailed: !isCancellation,
                credentialsToReturn: isCancellation ? credentials : nil
            )
            throw Self.mapError(recordedFailure ?? error)
        }
    }

    private func ensureEncoder() throws -> WeChatOpusEncoder {
        if let encoder { return encoder }
        let created = try WeChatOpusEncoder()
        encoder = created
        return created
    }

    private func configureSession(
        credentials activeCredentials: WeChatBootstrapCredentials,
        channel activeChannel: WeChatNotifyChannel,
        fromStandby: Bool
    ) {
        self.credentials = activeCredentials
        self.channel = activeChannel
        usedStandbyChannel = fromStandby
        reconnectedStandbyOnce = false
        voiceID = activeCredentials.newVoiceID()
        state = WeChatTranscriptState()
        inputEnded = false
        sequence = 0
        totalBytesSent = 0
        finishing = false
        failureReason = nil
    }

    private func prepareFreshSession(credentials activeCredentials: WeChatBootstrapCredentials) {
        guard !closed, channel == nil else { return }
        credentials = activeCredentials
        usedStandbyChannel = false
        reconnectedStandbyOnce = false
        voiceID = activeCredentials.newVoiceID()
        state = WeChatTranscriptState()
        inputEnded = false
        sequence = 0
        totalBytesSent = 0
        finishing = false
        failureReason = nil
        startUploader()
    }

    func enqueue(_ pcm: Data) throws {
        if let failureReason { throw failureReason }
        guard !closed, !finishing, !pcm.isEmpty else {
            if closed || Task.isCancelled { throw CancellationError() }
            return
        }
        let encoder = try ensureEncoder()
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

        let totalTimeout = finalizationTotalTimeout
        let timeoutTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: totalTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.finalizationTimedOut()
        }
        defer { timeoutTask.cancel() }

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
            // Ask immediately: the tail response often already carries the final state,
            // and a full packet interval of idle waiting only adds latency after key-up.
            var nextPoll = clock.now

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
                    // Polling runs alongside the independent push channel. A transient poll
                    // failure does not end the session while pushes can still deliver a final.
                    do { try await sendEndPoll() }
                    catch is URLError { }
                    nextPoll = clock.now + .milliseconds(state.packetIntervalMs)
                    continue
                }
                try await waitForStateChange(until: min(nextPoll, finalizationDeadline))
            }
            throw failureReason ?? CancellationError()
        } catch {
            let resolved = failureReason ?? error
            let isCancellation = resolved is CancellationError || Task.isCancelled || closed
            await shutdown(
                invalidateCredentials: !isCancellation && credentialsInvalidated,
                transportFailed: !isCancellation && transportFailed,
                credentialsToReturn: (isCancellation || !credentialsInvalidated) ? credentials : nil
            )
            throw Self.mapError(resolved)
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
        guard uploader == nil else { return }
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
                if let failureReason { throw failureReason }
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
                        try await waitForInFlightUploadsToDrain()
                        try Task.checkCancellation()
                        guard !closed else { return }
                        sequence += 1
                        let packetSeq = sequence
                        totalBytesSent += UInt64(payload.count)
                        hasSentPacket = true
                        state.markEndSent(sequence: packetSeq)
                        try launchUpload(payload: payload, sequence: packetSeq, isEnd: true, totalBytes: totalBytesSent)
                        noteFinalizationProgress()
                        try await waitForInFlightUploadsToDrain()
                        break
                    }

                    let sendImmediately = inputEnded
                    if sendImmediately || !hasSentPacket || limitReached || intervalElapsed {
                        if !sendImmediately, hasSentPacket, let targetSendAt = nextAllowedSendAt, now < targetSendAt {
                            try await clock.sleep(for: targetSendAt - now)
                            try Task.checkCancellation()
                            guard !closed else { return }
                            drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)
                        }
                        drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)
                        let sendAsEnd = inputEnded && pendingFrames.isEmpty
                        if sendAsEnd {
                            // The end packet is the server's ordering barrier: never launch it
                            // while an earlier upload (or its response) is still in flight.
                            try await waitForInFlightUploadsToDrain()
                        } else {
                            try await waitForUploadCapacity(currentUploadWindow())
                            try Task.checkCancellation()
                            guard !closed else { return }
                            drainPendingFrames(into: &packetBuffer, hasAudioInPacket: &hasAudioInPacket)
                        }
                        try Task.checkCancellation()
                        guard !closed else { return }
                        let payload = packetBuffer
                        packetBuffer = Data()
                        hasAudioInPacket = false
                        hasSentPacket = true
                        // Measure pacing from request start instead of response end so RTT
                        // does not stack onto every chunk interval.
                        let sendStartedAt = clock.now
                        sequence += 1
                        let packetSeq = sequence
                        totalBytesSent += UInt64(payload.count)
                        if sendAsEnd { state.markEndSent(sequence: packetSeq) }
                        try launchUpload(payload: payload, sequence: packetSeq, isEnd: sendAsEnd, totalBytes: totalBytesSent)
                        nextAllowedSendAt = sendStartedAt + .milliseconds(state.packetIntervalMs)
                        if sendAsEnd {
                            noteFinalizationProgress()
                            try await waitForInFlightUploadsToDrain()
                            break
                        }
                    } else if let targetSendAt = nextAllowedSendAt {
                        try await waitUploadWake(until: targetSendAt)
                    }
                } else if inputEnded && pendingFrames.isEmpty {
                    if totalBytesSent > 0 {
                        try await waitForInFlightUploadsToDrain()
                        try Task.checkCancellation()
                        guard !closed else { return }
                        sequence += 1
                        let packetSeq = sequence
                        state.markEndSent(sequence: packetSeq)
                        try launchUpload(payload: Data(), sequence: packetSeq, isEnd: true, totalBytes: totalBytesSent)
                        noteFinalizationProgress()
                        try await waitForInFlightUploadsToDrain()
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

    private func sendEndPoll() async throws {
        if state.endSequence == nil {
            state.markEndSent(sequence: sequence)
        }
        guard !closed, var activeCredentials = credentials, let activeTransport = transport else {
            throw CancellationError()
        }
        let taskID = activeCredentials.nextTaskID()
        credentials = activeCredentials
        let request = try WeChatASRProtocol.buildRecognizeHTTPRequest(
            credentials: activeCredentials,
            voiceID: voiceID,
            chunk: Data(),
            sequence: 0,
            isEnd: true,
            totalBytes: totalBytesSent,
            taskID: taskID
        )
        let (data, statusCode, elapsed) = try await sendAudioRequestWithRetry(
            request: request,
            transport: activeTransport
        )
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if let error = handleUploadResponse(
            data: data,
            statusCode: statusCode,
            credentials: activeCredentials,
            elapsed: elapsed,
            isEnd: false
        ) {
            throw error
        }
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

    private func launchUpload(payload: Data, sequence: UInt64, isEnd: Bool, totalBytes: UInt64) throws {
        guard !closed, let activeTransport = transport, var activeCredentials = credentials else {
            throw CancellationError()
        }
        let taskID = activeCredentials.nextTaskID()
        credentials = activeCredentials
        let request = try WeChatASRProtocol.buildRecognizeHTTPRequest(
            credentials: activeCredentials,
            voiceID: voiceID,
            chunk: payload,
            sequence: sequence,
            isEnd: isEnd,
            totalBytes: totalBytes,
            taskID: taskID
        )
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performUploadTask(
                request: request,
                transport: activeTransport,
                credentials: activeCredentials,
                sequence: sequence,
                isEnd: isEnd
            )
        }
        inFlightUploads[sequence] = task
    }

    private func performUploadTask(
        request: URLRequest,
        transport activeTransport: any WeChatASRTransport,
        credentials activeCredentials: WeChatBootstrapCredentials,
        sequence: UInt64,
        isEnd: Bool
    ) async {
        do {
            let (data, statusCode, elapsed) = try await sendAudioRequestWithRetry(
                request: request,
                transport: activeTransport
            )
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            let error = handleUploadResponse(
                data: data,
                statusCode: statusCode,
                credentials: activeCredentials,
                elapsed: elapsed,
                isEnd: isEnd
            )
            finishInFlightUpload(sequence)
            if let error {
                fail(Self.mapError(error), invalidateCredentials: credentialsInvalidated, transportFailed: false)
            }
        } catch {
            finishInFlightUpload(sequence)
            guard !Task.isCancelled, !closed, !(error is CancellationError) else { return }
            transportFailed = true
            fail(Self.mapError(error), invalidateCredentials: credentialsInvalidated, transportFailed: true)
        }
    }

    private func sendAudioRequestWithRetry(
        request: URLRequest,
        transport activeTransport: any WeChatASRTransport
    ) async throws -> (Data, Int, Duration) {
        var attempt = 0
        while true {
            attempt += 1
            let started = ContinuousClock.now
            do {
                let (data, statusCode) = try await activeTransport.performHTTP(request)
                return (data, statusCode, started.duration(to: .now))
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                guard Self.isRetryableTransportError(error),
                      attempt < WeChatASRProtocol.uploadMaxAttempts else {
                    throw error
                }
                do {
                    try await ContinuousClock().sleep(
                        for: .milliseconds(WeChatASRProtocol.uploadRetryDelayMilliseconds * attempt)
                    )
                } catch {
                    throw CancellationError()
                }
                try Task.checkCancellation()
            }
        }
    }

    private static func isRetryableTransportError(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch URLError.Code(rawValue: nsError.code) {
        case .cancelled, .badURL, .unsupportedURL, .userCancelledAuthentication, .userAuthenticationRequired:
            return false
        default:
            return true
        }
    }

    @discardableResult
    private func handleUploadResponse(
        data: Data,
        statusCode: Int,
        credentials activeCredentials: WeChatBootstrapCredentials,
        elapsed: Duration,
        isEnd: Bool
    ) -> Error? {
        guard statusCode == 200 else {
            credentialsInvalidated = true
            return WeChatASRStandbyPool.serviceError
        }
        recordUploadRTT(elapsed)
        guard !data.isEmpty else {
            if isEnd { noteFinalizationProgress() }
            return nil
        }
        let plain: Data
        do {
            plain = try WeChatAES.decrypt(data, key: activeCredentials.scene2AESKey)
        } catch {
            credentialsInvalidated = true
            return error
        }
        do {
            if let parsed = try WeChatASRProtocol.parseRecognizeResponse(plain) {
                try accept(parsed)
            }
        } catch {
            return error
        }
        if isEnd { noteFinalizationProgress() }
        return nil
    }

    private func recordUploadRTT(_ duration: Duration) {
        let components = duration.components
        let milliseconds = Double(components.seconds) * 1000
            + Double(components.attoseconds) / 1_000_000_000_000_000
        let clamped = min(max(milliseconds, 1), 5000)
        if let current = smoothedUploadRTTMilliseconds {
            smoothedUploadRTTMilliseconds = current * 0.7 + clamped * 0.3
        } else {
            smoothedUploadRTTMilliseconds = clamped
        }
    }

    private func currentUploadWindow() -> Int {
        if inputEnded { return WeChatASRProtocol.maxConcurrentUploads }
        let interval = max(1, state.packetIntervalMs)
        let rtt = smoothedUploadRTTMilliseconds ?? Double(interval)
        let desired = Int(ceil(rtt / Double(interval))) + 1
        return min(
            WeChatASRProtocol.maxConcurrentUploads,
            max(WeChatASRProtocol.minConcurrentUploads, desired)
        )
    }

    private func waitForUploadCapacity(_ capacity: Int) async throws {
        while !closed && !Task.isCancelled {
            if let failureReason { throw failureReason }
            if inFlightUploads.count < capacity { return }
            await waitForUploadCompletion()
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
        }
    }

    private func waitForInFlightUploadsToDrain() async throws {
        while !closed && !Task.isCancelled {
            if let failureReason { throw failureReason }
            if inFlightUploads.isEmpty { return }
            await waitForUploadCompletion()
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
        }
    }

    private func waitForUploadCompletion() async {
        await withCheckedContinuation { continuation in
            if inFlightUploads.isEmpty || closed || failureReason != nil || Task.isCancelled {
                continuation.resume()
                return
            }
            uploadCapacityWaiter?.resume()
            uploadCapacityWaiter = continuation
        }
    }

    private func finishInFlightUpload(_ sequence: UInt64) {
        inFlightUploads.removeValue(forKey: sequence)
        wakeUploadCapacityWaiter()
    }

    private func wakeUploadCapacityWaiter() {
        let waiter = uploadCapacityWaiter
        uploadCapacityWaiter = nil
        waiter?.resume()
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

    private func finalizationTimedOut() {
        guard finishing, !closed, failureReason == nil, !state.isTerminal else { return }
        fail(
            PluginError.network("等待微信定稿超过最长等待时间，已停止；中间草稿保留在面板。"),
            invalidateCredentials: false,
            transportFailed: false
        )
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
        for task in inFlightUploads.values {
            task.cancel()
        }
        inFlightUploads.removeAll(keepingCapacity: false)
        smoothedUploadRTTMilliseconds = nil
        wakeUploadCapacityWaiter()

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
    var acceptsAudioBeforeStartCompletes: Bool { true }

    private let worker: WeChatASRWorker
    private var started = false
    private var closed = false
    private var failureReason: Error?

    init(
        pool: WeChatASRStandbyPool = .shared,
        finalizationIdleTimeout: Duration = .seconds(18),
        finalizationTotalTimeout: Duration = .seconds(25)
    ) {
        self.worker = WeChatASRWorker(
            pool: pool,
            finalizationIdleTimeout: finalizationIdleTimeout,
            finalizationTotalTimeout: finalizationTotalTimeout
        )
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
