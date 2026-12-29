import Foundation
import UntitledCore

/// In-memory anonymous bearer token cache. No account credentials or cookies are used.
@MainActor final class DoubaoIMETokenStore {
    static let shared = DoubaoIMETokenStore()

    private var cachedToken: String?
    private var expiresAt: Date?
    private var generation = 0
    private let fetch: @Sendable (URLSession) async throws -> (token: String, expiration: Date)

    init(fetch: @escaping @Sendable (URLSession) async throws -> (token: String, expiration: Date)
         = { try await DoubaoIMEASRProtocol.fetchToken(using: $0) }) {
        self.fetch = fetch
    }

    func token(using session: URLSession, now: Date = Date()) async throws -> String {
        if let cachedToken, let expiresAt, expiresAt > now.addingTimeInterval(300) {
            return cachedToken
        }
        cachedToken = nil; expiresAt = nil
        let expected = generation
        let value = try await fetch(session)
        try Task.checkCancellation()
        guard expected == generation else { throw CancellationError() }
        cachedToken = value.token; expiresAt = value.expiration
        return value.token
    }

    func clear() {
        generation &+= 1
        cachedToken = nil; expiresAt = nil
    }
}

/// One bounded live session using the native Input Method ASR WebSocket protocol.
/// The anonymous token is retained only in memory and every connection is closed on
/// completion, cancellation, timeout or deallocation. A session never retries audio.
@MainActor final class DoubaoIMEASRClient: DictationSpeechSession {
    var onTranscript: ((String) -> Void)?
    var onRecognitionProgress: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private let tokenStore: DoubaoIMETokenStore
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var finishSendTask: Task<Void, Never>?
    private var finishCompletionTask: Task<Void, Never>?
    private var waiter: (event: String, continuation: CheckedContinuation<DoubaoIMEASRProtocol.Message, Error>)?
    private var finishContinuation: CheckedContinuation<String, Error>?
    private var operationStarted: TimeInterval?
    private var finalizationDeadline: ContinuousClock.Instant?
    private var closed = false
    private var ready = false
    private var finishing = false
    private var finishCompletionStarted = false
    private var sessionFinished = false
    private var token = ""
    private var taskID = ""
    private var sequence = 0
    private var transcript = DoubaoIMETranscript()
    private var recentMessageIDs: [String] = []
    private let finalizationTotalTimeout: Duration

    init(tokenStore: DoubaoIMETokenStore = .shared,
         finalizationTotalTimeout: Duration = .seconds(25)) {
        self.tokenStore = tokenStore
        self.finalizationTotalTimeout = finalizationTotalTimeout
    }

    isolated deinit { cancel() }

    func start() async throws {
        guard session == nil, !closed else { throw CancellationError() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = TimeInterval(DoubaoASRLimits.maximumSeconds + 60)
        let session = URLSession(configuration: configuration)
        self.session = session
        operationStarted = ProcessInfo.processInfo.systemUptime
        watchdog = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard let self, !self.closed else { return }
                    if self.finishing, let deadline = self.finalizationDeadline,
                       ContinuousClock.now >= deadline {
                        self.handleWatchdogTimeout(absolute: true)
                        return
                    }
                    guard let started = self.operationStarted,
                          ProcessInfo.processInfo.systemUptime - started > 15 else { continue }
                    self.handleWatchdogTimeout(absolute: false)
                    return
                }
            } catch {}
        }
        do {
            let token = try await tokenStore.token(using: session)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            self.token = token
            taskID = UUID().uuidString.lowercased()
            operationStarted = ProcessInfo.processInfo.systemUptime
            var request = URLRequest(url: DoubaoIMEASRProtocol.gateway, timeoutInterval: 15)
            request.setValue("v2", forHTTPHeaderField: "proto-version")
            request.setValue("2", forHTTPHeaderField: "sdk-version")
            request.setValue(DoubaoIMEASRProtocol.makeDeviceID(), forHTTPHeaderField: "x-tt-e-k")
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = DoubaoASRLimits.messageBytes
            self.socket = socket
            socket.resume()
            reader = Task { [weak self, socket] in
                do {
                    while !Task.isCancelled {
                        let frame = try await socket.receive()
                        try Task.checkCancellation()
                        let message: DoubaoIMEASRProtocol.Message
                        switch frame {
                        case .data(let data): message = try DoubaoIMEASRProtocol.decode(data)
                        case .string(let text): message = try DoubaoIMEASRProtocol.decode(Data(text.utf8))
                        @unknown default: throw PluginError.invalid("豆包输入法返回了未知语音消息。")
                        }
                        try self?.receive(message)
                        if self?.closed != false { break }
                    }
                } catch {
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    if error is PluginError { self.fail(error) }
                    else if error is DecodingError { self.fail(PluginError.invalid("豆包输入法语音响应无法解析，已停止听写。")) }
                    else { self.transportFailed(PluginError.network("豆包输入法语音连接中断；未定稿的草稿保留在面板。")) }
                }
            }
            let task = try await command("StartTask", payload: "{}", expecting: "TaskStarted")
            guard task.taskID.isEmpty || task.taskID == taskID else {
                throw PluginError.invalid("豆包输入法语音任务标识不匹配。")
            }
            _ = try await command("StartSession", payload: "{}", expecting: "SessionStarted")
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            ready = true
            operationStarted = nil
        } catch {
            cancel()
            if error is CancellationError || error is PluginError { throw error }
            throw PluginError.network("无法连接豆包输入法语音，请检查网络或稍后重试。")
        }
    }

    func send(_ pcm: Data) async throws {
        guard ready, !closed, !finishing, let socket else { throw CancellationError() }
        guard !pcm.isEmpty, pcm.count <= DoubaoASRLimits.audioBufferBytes, pcm.count % 2 == 0 else {
            throw PluginError.invalid("麦克风音频格式无效。")
        }
        let sequence = self.sequence
        self.sequence += 1
        operationStarted = ProcessInfo.processInfo.systemUptime
        defer { operationStarted = nil }
        let packet = DoubaoIMEASRProtocol.request(
            "TaskRequest", taskID: taskID, token: token, payload: "{}", audio: pcm, sequence: sequence
        )
        guard packet.count <= DoubaoASRLimits.messageBytes else {
            throw PluginError.invalid("豆包输入法音频请求超过大小预算。")
        }
        do {
            try await socket.send(.data(packet))
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw PluginError.network("音频发送失败，已停止听写；请检查网络后重试。")
        }
    }

    func finish() async throws -> String {
        try Task.checkCancellation()
        guard ready, !closed, socket != nil else { throw CancellationError() }
        ready = false
        finishing = true
        finalizationDeadline = ContinuousClock.now + finalizationTotalTimeout
        operationStarted = ProcessInfo.processInfo.systemUptime
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                finishContinuation = continuation
                if sessionFinished, transcript.hasFinal {
                    attemptCompleteFinish()
                } else {
                    sendFinishSession()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        close(code: .goingAway)
    }

    private func command(
        _ event: String,
        payload: String? = nil,
        expecting: String
    ) async throws -> DoubaoIMEASRProtocol.Message {
        guard !closed, waiter == nil, let socket else { throw CancellationError() }
        operationStarted = ProcessInfo.processInfo.systemUptime
        defer { operationStarted = nil }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter = (expecting, continuation)
                let packet = DoubaoIMEASRProtocol.request(
                    event, taskID: taskID, token: token, payload: payload
                )
                Task { [weak self, socket] in
                    do { try await socket.send(.data(packet)) }
                    catch {
                        guard !Task.isCancelled else { return }
                        self?.fail(PluginError.network("无法发送豆包输入法语音请求，请检查网络。"))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    private func sendFinishSession() {
        guard !closed, let socket, finishContinuation != nil else { return }
        let packet = DoubaoIMEASRProtocol.request(
            "FinishSession", taskID: taskID, token: token, payload: nil
        )
        finishSendTask = Task { [weak self, socket] in
            do {
                try await socket.send(.data(packet))
            } catch {
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.fail(PluginError.network("豆包输入法定稿请求未能送达；请在面板核对已保留的文字。"))
                return
            }
            guard !Task.isCancelled, let self, !self.closed else { return }
            self.operationStarted = ProcessInfo.processInfo.systemUptime
            self.attemptCompleteFinish()
        }
    }

    private func attemptCompleteFinish() {
        guard !closed, finishing, sessionFinished, transcript.hasFinal,
              !finishCompletionStarted, finishContinuation != nil, let socket else { return }
        finishCompletionStarted = true
        let finalText = transcript.finalText ?? ""
        let packet = DoubaoIMEASRProtocol.request(
            "FinishTask", taskID: taskID, token: token, payload: nil
        )
        finishCompletionTask = Task { [weak self, socket] in
            // Cleanup is best-effort; the sealed final result is already authoritative.
            try? await socket.send(.data(packet))
            guard let self, !self.closed else { return }
            self.finishCompletionTask = nil
            let continuation = self.finishContinuation
            self.finishContinuation = nil
            self.close(code: .normalClosure)
            continuation?.resume(returning: finalText)
        }
    }

    private func completeWithFinal(_ finalText: String) {
        guard !closed, let continuation = finishContinuation else { return }
        finishContinuation = nil
        close(code: .normalClosure)
        continuation.resume(returning: finalText)
    }

    private func receive(_ message: DoubaoIMEASRProtocol.Message) throws {
        guard !closed else { return }
        if let status = message.statusCode, status != DoubaoIMEASRProtocol.successStatusCode {
            if status == 40_200_001 { tokenStore.clear() }
            if status == 40_200_001 {
                throw PluginError.invalid("豆包输入法语音鉴权失败，请重试。")
            }
            throw PluginError.invalid("豆包输入法语音拒绝了本次请求（状态 \(status)），请稍后重试。")
        }
        if message.event == "SessionFailed" || message.event == "TaskFailed" || message.event.hasSuffix("Failed") {
            throw PluginError.invalid("豆包输入法语音拒绝了本次请求，请稍后重试。")
        }
        if !message.taskID.isEmpty, !taskID.isEmpty, message.taskID != taskID {
            throw PluginError.invalid("豆包输入法语音会话标识不匹配。")
        }
        if !message.messageID.isEmpty {
            guard !recentMessageIDs.contains(message.messageID) else { return }
            recentMessageIDs.append(message.messageID)
            if recentMessageIDs.count > 64 { recentMessageIDs.removeFirst() }
        }
        if !message.payload.isEmpty {
            let previous = transcript
            let changed = try transcript.consume(message.payload)
            if changed {
                if transcript.text != previous.text {
                    onTranscript?(transcript.text)
                }
                noteProgress()
                onRecognitionProgress?()
            }
        }
        if message.event == "SessionFinished" {
            sessionFinished = true
            noteProgress()
            onRecognitionProgress?()
            attemptCompleteFinish()
        }
        if let waiter, waiter.event == message.event {
            self.waiter = nil
            waiter.continuation.resume(returning: message)
        } else if message.event == "TaskStarted" || message.event == "SessionStarted" {
            noteProgress()
            onRecognitionProgress?()
        }
        if finishing, transcript.hasFinal, sessionFinished {
            attemptCompleteFinish()
        }
    }

    private func handleWatchdogTimeout(absolute: Bool) {
        if finishing, let final = transcript.finalText {
            completeWithFinal(final)
        } else {
            let message: String
            if finishing {
                message = absolute
                    ? "等待豆包输入法定稿超过最长等待时间，已停止；中间草稿保留在面板。"
                    : "等待豆包输入法定稿超时，已停止；中间草稿保留在面板。"
            } else {
                message = "豆包输入法语音响应超时，已停止录音；可重新开始。"
            }
            fail(PluginError.network(message))
        }
    }

    private func noteProgress() {
        if finishing, !closed {
            operationStarted = ProcessInfo.processInfo.systemUptime
        }
    }

    private func transportFailed(_ error: Error) {
        if finishing, let final = transcript.finalText {
            completeWithFinal(final)
            return
        }
        fail(error)
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        let callback = onFailure
        close(code: .goingAway, error: error)
        callback?(error)
    }

    private func close(code: URLSessionWebSocketTask.CloseCode, error: Error = CancellationError()) {
        guard !closed else { return }
        closed = true
        ready = false
        finishing = false
        finishCompletionStarted = false
        sessionFinished = false
        reader?.cancel(); reader = nil
        watchdog?.cancel(); watchdog = nil
        finishSendTask?.cancel(); finishSendTask = nil
        finishCompletionTask?.cancel(); finishCompletionTask = nil
        socket?.cancel(with: code, reason: nil); socket = nil
        session?.invalidateAndCancel(); session = nil
        let pendingCommand = waiter; waiter = nil
        pendingCommand?.continuation.resume(throwing: error)
        let pendingFinish = finishContinuation; finishContinuation = nil
        pendingFinish?.resume(throwing: error)
        operationStarted = nil
        finalizationDeadline = nil
        token = ""; taskID = ""; sequence = 0
        transcript = DoubaoIMETranscript()
        recentMessageIDs.removeAll()
        onTranscript = nil
        onRecognitionProgress = nil
        onFailure = nil
    }
}
