import Foundation
import UntitledPluginSDK

struct WeChatLiveUpdate: Decodable {
    enum Phase: String, Decodable {
        case connecting, recording, finishing, done, error, cancelled
    }

    let phase: Phase
    let text: String?
    let completion: String?

    static func decode(_ message: URLSessionWebSocketTask.Message) throws -> Self {
        guard case let .string(json) = message, json.utf8.count <= DoubaoASRLimits.messageBytes,
              let update = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
              (update.text?.utf16.count ?? 0) <= DoubaoASRLimits.textLength else {
            throw PluginError.invalid("本机 FreeASR 返回了无法读取的微信听写结果，请检查服务版本。")
        }
        return update
    }

    func finalText(afterFinish: Bool) throws -> String {
        guard phase == .done, afterFinish, let text,
              completion == "confirmed" || (completion == "no_text" && text.isEmpty) else {
            throw PluginError.invalid("微信未确认定稿。已收到的草稿保留在面板中。")
        }
        return text
    }
}

private final class WeChatLoopbackDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

/// A single stream to the same local FreeASR endpoint as the web client.
@MainActor final class WeChatASRClient: DictationSpeechSession {
    var onTranscript: ((String) -> Void)?
    var onFailure: ((Error) -> Void)?
    private var connection: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var finishSender: Task<Void, Never>?
    private var finishWaiter: CheckedContinuation<String, Error>?
    private var draft = ""
    private var closed = false

    isolated deinit { cancel() }

    func start() async throws {
        guard connection == nil, !closed else { throw CancellationError() }
        let endpoint = URL(string: "ws://127.0.0.1:8765/api/live")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = TimeInterval(DoubaoASRLimits.maximumSeconds + 30)
        let connection = URLSession(configuration: configuration, delegate: WeChatLoopbackDelegate(), delegateQueue: nil)
        let socket = connection.webSocketTask(with: endpoint)
        socket.maximumMessageSize = DoubaoASRLimits.messageBytes
        self.connection = connection
        self.socket = socket
        socket.resume()
        do {
            try await socket.send(.string(#"{"sample_rate":16000}"#))
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
        } catch {
            let failure: any Error = closed || Task.isCancelled ? CancellationError() : Self.connectionError
            close(.failure(failure))
            throw failure
        }
        reader = Task { [weak self, socket] in
            do {
                while !Task.isCancelled {
                    let frame = try await socket.receive()
                    try Task.checkCancellation()
                    guard let self else { return }
                    try self.receive(WeChatLiveUpdate.decode(frame))
                    if self.closed { return }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error is PluginError ? error : Self.connectionError)
            }
        }
    }

    func send(_ pcm: Data) async throws {
        guard let socket, finishWaiter == nil else { throw CancellationError() }
        do {
            try await socket.send(.data(pcm))
        } catch {
            if closed || Task.isCancelled { throw CancellationError() }
            throw Self.connectionError
        }
    }

    func finish() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                guard !Task.isCancelled, let socket, finishWaiter == nil else {
                    waiter.resume(throwing: CancellationError())
                    return
                }
                finishWaiter = waiter
                finishSender = Task { [weak self, socket] in
                    do {
                        try await socket.send(.string("finish"))
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.fail(Self.connectionError)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        close(.failure(CancellationError()))
    }

    private func receive(_ update: WeChatLiveUpdate) throws {
        switch update.phase {
        case .connecting, .recording, .finishing:
            if let text = update.text, draft != text {
                draft = text
                onTranscript?(text)
            }
        case .done:
            close(.success(try update.finalText(afterFinish: finishWaiter != nil)))
        case .error, .cancelled:
            throw PluginError.invalid("微信听写未完成，请查看本机 FreeASR 的运行状态后重试。")
        }
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        let callback = onFailure
        close(.failure(error))
        callback?(error)
    }

    private func close(_ result: Result<String, Error>) {
        guard !closed else { return }
        closed = true
        reader?.cancel()
        reader = nil
        finishSender?.cancel()
        finishSender = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        connection?.invalidateAndCancel()
        connection = nil
        draft = ""
        let waiter = finishWaiter
        finishWaiter = nil
        onTranscript = nil
        onFailure = nil
        waiter?.resume(with: result)
    }

    private static var connectionError: PluginError {
        .invalid("本机 FreeASR 连接不可用。请确认端口 8765 的服务已启动，或在语音输入设置中选择豆包。")
    }
}
