import Combine
import UntitledCore
import Foundation

enum DictationProvider: String, CaseIterable, Codable, Sendable {
    case doubao, doubaoIME, wechat

    var title: String {
        switch self {
        case .doubao: "豆包"
        case .doubaoIME: "豆包输入法"
        case .wechat: "微信"
        }
    }

    @MainActor func makeSession() -> any DictationSpeechSession {
        switch self {
        case .doubao: DoubaoASRClient()
        case .doubaoIME: DoubaoIMEASRClient()
        case .wechat: WeChatASRClient()
        }
    }
}

struct DictationPreferences: Codable, Equatable, Sendable {
    var maximumSeconds: Int
    var inputDeviceUID: String?
    var compatibilityPaste: Bool
    var provider: DictationProvider
    var wechatFastWake: Bool
    init(maximumSeconds: Int = 180, inputDeviceUID: String? = nil, compatibilityPaste: Bool = false,
         provider: DictationProvider = .doubao, wechatFastWake: Bool = false) {
        self.maximumSeconds = maximumSeconds; self.inputDeviceUID = inputDeviceUID
        self.compatibilityPaste = compatibilityPaste
        self.provider = provider
        self.wechatFastWake = wechatFastWake
    }
    // Ignore obsolete input-mode switches in older preferences.
    private enum CodingKeys: String, CodingKey { case maximumSeconds, inputDeviceUID, compatibilityPaste, provider, wechatFastWake }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        maximumSeconds = try values.decodeIfPresent(Int.self, forKey: .maximumSeconds) ?? 180
        inputDeviceUID = try values.decodeIfPresent(String.self, forKey: .inputDeviceUID)
        compatibilityPaste = try values.decodeIfPresent(Bool.self, forKey: .compatibilityPaste) ?? false
        provider = try values.decodeIfPresent(DictationProvider.self, forKey: .provider) ?? .doubao
        wechatFastWake = try values.decodeIfPresent(Bool.self, forKey: .wechatFastWake) ?? false
    }
    static func loadsWeChatFastWake(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              data.count <= 4096,
              let value = try? JSONDecoder().decode(DictationPreferences.self, from: data),
              (try? value.validate()) != nil else {
            return false
        }
        return value.provider == .wechat && value.wechatFastWake
    }
    func validate() throws {
        guard (30...DoubaoASRLimits.maximumSeconds).contains(maximumSeconds) else {
            throw PluginError.invalid("单次听写上限须为 30–300 秒。")
        }
        if let inputDeviceUID {
            guard !inputDeviceUID.isEmpty, inputDeviceUID.utf8.count <= 1024,
                  !inputDeviceUID.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                throw PluginError.invalid("麦克风选择无效，请重新选择输入设备。")
            }
        }
    }
}

enum DictationGesture: Equatable { case toggle, hold(UUID) }
enum DictationPhase: String { case idle, connecting, listening, finishing
    var title: String {
        switch self {
        case .idle: "准备就绪"
        case .connecting: "正在连接"
        case .listening: "正在聆听"
        case .finishing: "正在定稿"
        }
    }
}

@MainActor private final class DictationStartState {
    var finished = false
}

@MainActor package final class DoubaoDictationController: ObservableObject {
    static let pluginID = "com.untitled.doubao-speech-input"
    let history: DictationHistory
    private(set) var finalResultID: UUID?
    @Published private(set) var phase: DictationPhase = .idle
    @Published private(set) var transcript = ""
    @Published private(set) var captionSlice = DictationCaptionSlice("")
    var bubblePreview: String { captionSlice.summary }
    @Published private(set) var lastResult = ""
    @Published private(set) var notice = ""
    /// Latest stable transcript kept when an unfinished session fails on the network.
    /// Displayed separately from finals and never written to the input target or history.
    @Published private(set) var recoverableDraft = ""
    // Only the waveform observes this channel: audio packets must not re-layout the caption or panel.
    let waveReadings = CurrentValueSubject<DictationMeterReading, Never>(.quiet)
    private var meterReader: Task<Void, Never>?
    @Published private(set) var seconds = 0
    @Published private(set) var acknowledgedTextLength = 0
    @Published private(set) var audioDiagnostics: DictationAudioDiagnostics?
    @Published private(set) var recognitionUpdates = 0
    @Published private(set) var preferences = DictationPreferences()
    @Published private(set) var wechatStandbyStatus: WeChatStandbyStatus = .off
    var isBusy: Bool { phase != .idle }
    var statusTitle: String { phase == .finishing && finalTextToWrite != nil ? "正在更新输入框" : phase.title }
    var resultText: String { transcript.isEmpty ? lastResult : transcript }
    var isAllowed: () -> Bool = { false }
    var requirePermissions: (Set<HostPermissionID>) throws -> Void = { _ in throw PluginError.invalid("听写权限客户端尚未绑定。") }
    var hasInsertionAccess: () -> Bool = { false }
    var registerEscape: (DictationGesture, @escaping () -> Void) -> (() -> Void)? = { _, _ in nil }
    var hudStyle: () -> DictationHUDStyle = { .defaults }
    private var removeEscape: (() -> Void)?
    private let preferencesURL: URL?
    private let makeSession: (DictationProvider) -> any DictationSpeechSession
    private let makeMicrophone: () -> any DictationAudioSource
    private let makeTarget: () throws -> any DictationFinalInserting
    private let copyFinal: (String) throws -> Void
    private let makePasteTarget: () -> (any DictationFallbackPasting)?
    private let wechatStandby: any WeChatStandbyControlling
    private var pasteTarget: (any DictationFallbackPasting)?
    private let showsHUD: Bool
    private var session: (any DictationSpeechSession)?
    private var microphone: (any DictationAudioSource)?
    private var target: (any DictationFinalInserting)?
    private var hud: DictationHUD?, receipt: DictationHUD?
    private var receiptTimer: Task<Void, Never>?
    private var task: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var textWriter: Task<Void, Never>?
    private var generation: UUID?
    private var gesture: DictationGesture?
    private var postedAudioCapture = false
    private var finalTextToWrite: String?
    private var finalDeliveryWaiter: CheckedContinuation<Void, Never>?
    private var finishTimer: Task<Void, Never>?
    private var recognitionDeadline: ContinuousClock.Instant?
    private var recognitionTotalDeadline: ContinuousClock.Instant?
    private let recognitionBudget: Duration, recognitionTotalBudget: Duration, deliveryBudget: Duration
    isolated deinit {
        wechatStandby.onStatusChange = nil
        wechatStandby.update(enabled: false)
        dismissReceipt()
        releaseResources()
    }

    init(preferencesURL: URL? = nil, showsHUD: Bool = true,
         recognitionBudget: Duration = .seconds(18), recognitionTotalBudget: Duration = .seconds(30),
         deliveryBudget: Duration = .seconds(4),
         makeSession: ((DictationProvider) -> any DictationSpeechSession)? = nil,
         makeMicrophone: @escaping () -> any DictationAudioSource = { DictationMicrophone() },
         makeTarget: @escaping () throws -> any DictationFinalInserting = { try DictationTextTarget.capture() },
         copyFinal: @escaping (String) throws -> Void = { _ = try DictationClipboard.putFinal($0) },
         makePasteTarget: @escaping () -> (any DictationFallbackPasting)? = { DictationPasteFallback.capture() },
         wechatStandby: (any WeChatStandbyControlling)? = nil) {
        self.preferencesURL = preferencesURL; self.showsHUD = showsHUD
        self.recognitionBudget = recognitionBudget
        self.recognitionTotalBudget = recognitionTotalBudget
        self.deliveryBudget = deliveryBudget
        history = DictationHistory(preferencesURL: preferencesURL)
        self.makeSession = makeSession ?? { $0.makeSession() }
        self.makeMicrophone = makeMicrophone; self.makeTarget = makeTarget; self.copyFinal = copyFinal
        self.makePasteTarget = makePasteTarget
        let resolvedStandby = wechatStandby ?? (makeSession == nil ? WeChatASRStandbyCoordinator.shared : NoopWeChatStandbyController())
        self.wechatStandby = resolvedStandby
        self.wechatStandbyStatus = resolvedStandby.status
        resolvedStandby.onStatusChange = { [weak self] next in
            self?.wechatStandbyStatus = next
        }
        if let preferencesURL, FileManager.default.fileExists(atPath: preferencesURL.path) {
            do {
                let data = try Data(contentsOf: preferencesURL)
                guard data.count <= 4096 else { throw PluginError.invalid("听写设置文件过大。") }
                let value = try JSONDecoder().decode(DictationPreferences.self, from: data)
                try value.validate(); preferences = value
            } catch { notice = "听写设置无法读取，原文件已保留；可重新保存设置。" }
        }
    }

    func savePreferences(_ value: DictationPreferences) throws {
        guard !isBusy else { throw PluginError.invalid("请先结束听写，再修改设置。") }
        try value.validate()
        if let preferencesURL {
            try FileManager.default.createDirectory(at: preferencesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: preferencesURL, options: .atomic)
        }
        if preferences.provider == .doubaoIME && value.provider != .doubaoIME {
            DoubaoIMETokenStore.shared.clear()
        }
        if preferences.provider == .wechat && value.provider != .wechat {
            WeChatASRSessionCache.shared.clear()
            wechatStandby.teardown(clearCredentials: true)
        }
        preferences = value
        syncWeChatStandby()
    }

    func syncWeChatStandby() {
        guard isAllowed() else {
            wechatStandby.teardown(clearCredentials: true)
            return
        }
        if preferences.provider == .wechat {
            wechatStandby.update(enabled: preferences.wechatFastWake)
        } else {
            wechatStandby.teardown(clearCredentials: true)
        }
    }

    func teardownWeChatStandby() {
        wechatStandby.teardown(clearCredentials: true)
    }

    func toggle() throws {
        if isBusy { stopRecording() }
        else { try start(.toggle) }
    }
    func holdPressed(_ commandID: UUID) throws {
        guard !isBusy else { return }
        try start(.hold(commandID))
    }
    func holdReleased(_ commandID: UUID) {
        guard gesture == .hold(commandID) else { return }
        stopRecording()
    }

    func holdCancelled(_ commandID: UUID) {
        guard gesture == .hold(commandID) else { return }
        cancel(message: "按住说话已取消。")
    }

    private func start(_ gesture: DictationGesture) throws {
        guard isAllowed() else { throw PluginError.invalid("请先启用语音输入插件。") }
        dismissReceipt(); notice = ""
        // A new gesture explicitly supersedes the previous round's unconfirmed draft.
        recoverableDraft = ""
        // No editor/AX or clipboard access on start, during capture, or while waiting for ASR.
        do { try requirePermissions([.microphone]) }
        catch { notice = error.localizedDescription; throw error }
        let id = UUID(), session = makeSession(preferences.provider), microphone = makeMicrophone()
        // Notify peer audio playback to yield before opening the microphone AudioQueue.
        notifyAudioCaptureStarted()
        // Capture immediately on the user's gesture, including a short utterance released
        // before networking is ready. Startup has its own strictly bounded PCM allowance.
        do {
            try microphone.configureInputDevice(preferences.inputDeviceUID)
            try microphone.start()
        } catch {
            audioDiagnostics = microphone.diagnostics
            microphone.stop(); session.cancel()
            notifyAudioCaptureEnded()
            notice = error.localizedDescription
            throw error
        }
        self.session = session; self.microphone = microphone
        audioDiagnostics = microphone.diagnostics; recognitionUpdates = 0
        generation = id; self.gesture = gesture
        transcript = ""; lastResult = ""; finalResultID = nil; captionSlice = DictationCaptionSlice("")
        seconds = 0; acknowledgedTextLength = 0; finalTextToWrite = nil
        phase = .connecting
        refreshEscapeShortcut()
        if let readings = microphone.meterReadings {
            meterReader = Task { [weak self] in
                for await reading in readings {
                    guard !Task.isCancelled, let self, self.generation == id,
                          self.phase == .connecting || self.phase == .listening else { return }
                    self.waveReadings.send(reading)
                }
            }
        }
        if showsHUD {
            let hud = DictationHUD(style: hudStyle())
            self.hud = hud; hud.show(controller: self)
        }
        session.onTranscript = { [weak self] text in
            guard let self, self.generation == id, self.finalTextToWrite == nil else { return }
            // Partials (also during EndASR) are display-only. Replace the prior hypothesis;
            // never enqueue a target write from a callback, a UI redraw or a microphone tick.
            if text != self.transcript { self.noteRecognitionProgress() }
            self.display(text); self.recognitionUpdates += 1
        }
        session.onRecognitionProgress = { [weak self] in
            guard let self, self.generation == id else { return }
            self.noteRecognitionProgress()
        }
        session.onFailure = { [weak self] error in
            guard let self, self.generation == id, self.finalTextToWrite == nil else { return }
            self.failSession(error, message: error.localizedDescription)
        }
        let started = ProcessInfo.processInfo.systemUptime
        monitor = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard let self, self.generation == id else { return }
                    if self.phase == .connecting || self.phase == .listening {
                        self.seconds = Int(ProcessInfo.processInfo.systemUptime - started)
                        try self.microphone?.validateBuffer()
                        if let microphone = self.microphone { self.refreshAudioDiagnostics(microphone) }
                        if self.seconds >= 5, let audio = self.audioDiagnostics, audio.capturedBytes == 0 {
                            throw PluginError.invalid(audio.emptyResultReason)
                        }
                        try self.requirePermissions([.microphone])
                    }
                    if self.seconds >= self.preferences.maximumSeconds { self.stopRecording(allowCompatibilityPaste: false) }
                }
            } catch {
                guard let self, self.generation == id, !Task.isCancelled else { return }
                self.cancel(message: error is HostPermissionError ? "权限已失效，听写已停止。" : error.localizedDescription)
            }
        }
        task = Task { [weak self] in await self?.run(id: id, session: session, microphone: microphone) }
    }

    private func run(id: UUID, session: any DictationSpeechSession, microphone: any DictationAudioSource) async {
        do {
            if session.acceptsAudioBeforeStartCompletes {
                try await runOverlappingStart(id: id, session: session, microphone: microphone)
            } else {
                try await session.start()
                try Task.checkCancellation()
                guard generation == id, phase == .connecting || phase == .finishing, isAllowed() else { throw CancellationError() }
                try await streamAudioAndFinish(id: id, session: session, microphone: microphone, startupAlreadyRead: false)
            }
        } catch {
            guard generation == id else { return }
            let message = error is CancellationError ? "听写已取消。" :
                (error is HostPermissionError ? "权限已失效，听写已停止；请到宿主权限管理中处理。" : error.localizedDescription)
            failSession(error, message: message)
        }
    }

    private func runOverlappingStart(id: UUID, session: any DictationSpeechSession, microphone: any DictationAudioSource) async throws {
        let startState = DictationStartState()
        let startTask = Task { @MainActor () -> Result<Void, Error> in
            defer { startState.finished = true }
            do {
                try await session.start()
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        defer {
            if !startState.finished { startTask.cancel() }
        }

        var startupAlreadyRead = false
        while !startState.finished && (phase == .connecting || phase == .listening) {
            try Task.checkCancellation()
            guard generation == id, isAllowed() else { throw CancellationError() }
            let packet = try microphone.read()
            refreshAudioDiagnostics(microphone)
            if !startupAlreadyRead {
                microphone.setStreaming()
                startupAlreadyRead = true
            }
            do {
                try await transmit(packet.pcm, session: session)
            } catch {
                let result = await startTask.value
                if case .failure(let startError) = result { throw startError }
                throw error
            }
            if startState.finished || (phase != .connecting && phase != .listening) { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let result = await startTask.value
        if case .failure(let error) = result { throw error }
        try Task.checkCancellation()
        guard generation == id, isAllowed() else { throw CancellationError() }
        guard phase == .connecting || phase == .finishing else { throw CancellationError() }
        if phase == .connecting { phase = .listening }
        try await streamAudioAndFinish(id: id, session: session, microphone: microphone, startupAlreadyRead: startupAlreadyRead)
    }

    private func streamAudioAndFinish(
        id: UUID,
        session: any DictationSpeechSession,
        microphone: any DictationAudioSource,
        startupAlreadyRead: Bool
    ) async throws {
        try Task.checkCancellation()
        guard generation == id, phase == .connecting || phase == .listening || phase == .finishing, isAllowed() else {
            throw CancellationError()
        }
        noteRecognitionProgress()
        if !startupAlreadyRead {
            let startup = try microphone.read()
            refreshAudioDiagnostics(microphone)
            microphone.setStreaming()
            try await transmit(startup.pcm, session: session)
        }
        if phase == .connecting { phase = .listening }
        while phase == .listening {
            try Task.checkCancellation()
            guard generation == id, isAllowed() else { throw CancellationError() }
            let packet = try microphone.read()
            refreshAudioDiagnostics(microphone)
            try await transmit(packet.pcm, session: session)
            if phase == .listening { try await Task.sleep(for: .milliseconds(50)) }
        }
        try Task.checkCancellation()
        guard generation == id, phase == .finishing else { throw CancellationError() }
        // stopRecording() synchronously joined the input callback; flush bounded tail once.
        let tail = try microphone.read()
        refreshAudioDiagnostics(microphone)
        try await transmit(tail.pcm, session: session)
        let final = try await session.finish()
        try Task.checkCancellation()
        guard generation == id, isAllowed() else { throw CancellationError() }
        if final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if notice.isEmpty {
                notice = transcript.isEmpty ? (audioDiagnostics?.emptyResultReason ?? "本次没有识别到语音。") : "最终结果为空，已保留中间草稿；请核对后使用。"
            }
        } else {
            finalTextToWrite = final
            disarmEscape()
            display(final)
            finishTimer?.cancel(); finishTimer = nil
            recognitionDeadline = nil; recognitionTotalDeadline = nil
            try await completeFinal(final, id: id)
            return
        }
        releaseResources()
    }

    /// Network/connection loss before a final is the only case that keeps a recoverable draft.
    /// User cancellation, permission loss, and device errors keep their existing no-submit semantics.
    private func failSession(_ error: Error, message: String) {
        let text = transcript
        let isNetworkFailure: Bool
        if case PluginError.network = error {
            isNetworkFailure = true
        } else if let localized = error as? LocalizedError, let description = localized.errorDescription {
            isNetworkFailure = description.contains("检查网络") || description.contains("连接中断") ||
                description.contains("无法连接") || description.contains("连接失败")
        } else {
            isNetworkFailure = false
        }
        if isNetworkFailure, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, finalTextToWrite == nil {
            recoverableDraft = text
            notice = message + " 连接中断/网络失败，已保留未定稿草稿，可在面板复制。"
        } else {
            notice = finalTextToWrite == nil ? message : message + " 本次定稿仍可在面板复制。"
        }
        releaseResources()
    }

    private func refreshAudioDiagnostics(_ microphone: any DictationAudioSource) {
        if let value = microphone.diagnostics { audioDiagnostics = value }
    }

    private func transmit(_ pcm: Data, session: any DictationSpeechSession) async throws {
        for offset in stride(from: 0, to: pcm.count, by: 3200) {
            try Task.checkCancellation()
            try await session.send(pcm.subdata(in: offset..<min(offset + 3200, pcm.count)))
            try Task.checkCancellation()
            noteRecognitionProgress()
        }
    }
    func refreshEscapeShortcut() {
        disarmEscape()
        guard let id = generation, let gesture, finalTextToWrite == nil else { return }
        removeEscape = registerEscape(gesture) { [weak self] in
            guard let self, self.generation == id, self.finalTextToWrite == nil, self.isAllowed() else { return }
            self.cancel()
        }
    }

    private func disarmEscape() {
        let remove = removeEscape; removeEscape = nil; remove?()
    }

    func stopRecording(allowCompatibilityPaste: Bool = true) {
        guard phase == .connecting || phase == .listening else { return }
        phase = .finishing; stopMeter()
        microphone?.stop(); monitor?.cancel(); monitor = nil
        notifyAudioCaptureEnded()
        if allowCompatibilityPaste, preferences.compatibilityPaste, hasInsertionAccess() {
            pasteTarget = makePasteTarget()
        }
        if let id = generation { watchRecognition(id: id) }
    }
    func cancel(message: String = "听写已取消。") {
        // Lifecycle events and the cancel shortcut can also arrive while idle.
        dismissReceipt(); guard isBusy else { return }
        failSession(CancellationError(), message: message)
    }
    /// Explicitly discard the retained draft, including the previous round's draft on a new gesture.
    func clearRecoverableDraft() {
        guard !isBusy else { return }
        recoverableDraft = ""
    }

    func clearResult() {
        guard !isBusy else { return }
        transcript = ""; lastResult = ""; finalResultID = nil; notice = ""
    }

    private func display(_ text: String) {
        transcript = text
        if !text.isEmpty { lastResult = text }
        let slice = DictationCaptionSlice(text)
        if slice != captionSlice { captionSlice = slice }
    }

    /// Resolve the destination once, at the authoritative final (not key-up or the first draft).
    /// After a direct write attempt, never resolve a second field or synthesize a paste.
    private func completeFinal(_ text: String, id: UUID) async throws {
        try Task.checkCancellation()
        guard generation == id, isAllowed() else { throw CancellationError() }
        var focusNotExposed = false
        if hasInsertionAccess() {
            do { target = try makeTarget() }
            catch DictationTargetError.focusNotExposed {
                focusNotExposed = true
                notice = DictationTargetError.focusNotExposed.localizedDescription
            } catch { notice = error.localizedDescription }
        } else { notice = "未获辅助功能授权，无法直接插入。" }
        let attempted = target != nil
        if let target { await deliverFinal(text, to: target, id: id) }
        try Task.checkCancellation()
        guard generation == id, isAllowed() else { throw CancellationError() }
        // Only the owning run completes the result, after the worker has acknowledged,
        // failed or been revoked. No suspension between fallback and closing this session.
        if target == nil { copyUndeliveredFinal(text, wasAttempted: attempted, focusNotExposed: focusNotExposed) }
        finalResultID = id
        releaseResources()
        await history.record(id: id, text: text)
    }
    private func copyUndeliveredFinal(_ text: String, wasAttempted: Bool, focusNotExposed: Bool) {
        let message: String
        do {
            let result: DictationPasteFallback.Result
            if focusNotExposed, let pasteTarget, hasInsertionAccess() {
                result = try pasteTarget.deliver(text)
            } else { result = .notAttempted }
            switch result {
            case .notAttempted:
                try copyFinal(text)
                message = wasAttempted ? "定稿已复制，粘贴前请核对输入框" : "定稿已复制到剪贴板"
            case .copied: message = "定稿已复制，未发送粘贴"
            case .clipboardChanged: message = "剪贴板已更改，可在语音输入面板复制定稿"
            case .sent:
                notice = ""
                message = "已发送粘贴，若未出字可按 ⌘V"
            }
        } catch { message = "未能复制定稿，可在语音输入面板手动复制" }
        notice += (notice.isEmpty ? "" : " ") + message + "。"
        if let hud {
            hud.showReceipt(message); receipt = hud; self.hud = nil
            receiptTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.dismissReceipt()
            }
        }
    }
    private func dismissReceipt() {
        receiptTimer?.cancel(); receiptTimer = nil; receipt?.close(); receipt = nil
    }

    /// Called only by the single finish() result. A stalled AX read/ACK must not stall
    /// resource cleanup; the timer revokes this specific target and never resends its text.
    private func deliverFinal(_ text: String, to target: any DictationFinalInserting, id: UUID) async {
        await withCheckedContinuation { continuation in
            finalDeliveryWaiter = continuation
            armDeliveryTimeout(id: id)
            textWriter = Task { [weak self, target] in
                guard let self, self.generation == id else { return }
                defer { if self.generation == id { self.textWriter = nil; self.resolveDelivery() } }
                do {
                    try Task.checkCancellation()
                    guard self.isAllowed(), self.target === target else { throw CancellationError() }
                    guard self.hasInsertionAccess() else { throw PluginError.invalid("辅助功能授权已失效，无法直接插入。") }
                    try await target.commitFinal(text)
                    try Task.checkCancellation()
                    guard self.generation == id, self.target === target else { return }
                    self.acknowledgedTextLength = target.acknowledgedLength ?? text.utf16.count
                } catch {
                    guard self.generation == id, self.target === target else { return }
                    self.detachTarget(error)
                }
            }
        }
    }
    private func resolveDelivery() {
        let waiter = finalDeliveryWaiter; finalDeliveryWaiter = nil; waiter?.resume()
    }

    private func noteRecognitionProgress() {
        guard phase == .finishing, finalTextToWrite == nil else { return }
        recognitionDeadline = ContinuousClock.now + recognitionBudget
    }

    private func watchRecognition(id: UUID) {
        recognitionTotalDeadline = ContinuousClock.now + recognitionTotalBudget
        noteRecognitionProgress()
        finishTimer = Task { [weak self] in
            while let deadline = self?.recognitionDeadline {
                let sleepUntil = self?.recognitionTotalDeadline.map { min($0, deadline) } ?? deadline
                do { try await ContinuousClock().sleep(until: sleepUntil) } catch { return }
                guard !Task.isCancelled, let self, self.generation == id else { return }
                let now = ContinuousClock.now
                if let totalDeadline = self.recognitionTotalDeadline, now >= totalDeadline {
                    let message = "等待语音定稿超过最长等待时间，已停止；草稿保留在面板。"
                    self.failSession(PluginError.network(message), message: message)
                    return
                }
                guard let latestDeadline = self.recognitionDeadline else { return }
                if now >= latestDeadline {
                    let message = "持续未收到语音定稿进展，等待超时。"
                    self.failSession(PluginError.network(message), message: message)
                    return
                }
            }
        }
    }

    // Revoke the editor target before leaving finishing so a late worker cannot post text.
    private func armDeliveryTimeout(id: UUID) {
        finishTimer = Task { [weak self, deliveryBudget] in
            do { try await Task.sleep(for: deliveryBudget) } catch { return }
            guard let self, self.generation == id, self.finalDeliveryWaiter != nil else { return }
            self.detachTarget(PluginError.invalid("输入框未及时确认，已停止自动写入。"))
            self.textWriter?.cancel()
            self.resolveDelivery()
        }
    }
    private func detachTarget(_ error: Error) {
        target?.cancel(); target = nil
        notice = error.localizedDescription
    }
    private func stopMeter() {
        meterReader?.cancel(); meterReader = nil
        if waveReadings.value != .quiet { waveReadings.send(.quiet) }
    }
    private func notifyAudioCaptureStarted() {
        guard !postedAudioCapture else { return }
        postedAudioCapture = true
        NotificationCenter.default.post(name: .untitledAudioCaptureWillStart, object: nil)
    }

    private func notifyAudioCaptureEnded() {
        guard postedAudioCapture else { return }
        postedAudioCapture = false
        NotificationCenter.default.post(name: .untitledAudioCaptureDidEnd, object: nil)
    }

    private func releaseResources() {
        generation = nil; gesture = nil; pasteTarget = nil; disarmEscape(); stopMeter()
        finishTimer?.cancel(); finishTimer = nil; recognitionDeadline = nil
        recognitionTotalDeadline = nil; resolveDelivery()
        if let microphone { microphone.stop(); refreshAudioDiagnostics(microphone) }
        microphone = nil
        notifyAudioCaptureEnded()
        session?.cancel(); session = nil
        task?.cancel(); task = nil; monitor?.cancel(); monitor = nil
        target?.cancel(); target = nil; finalTextToWrite = nil; captionSlice = DictationCaptionSlice("")
        textWriter?.cancel(); textWriter = nil
        hud?.close(); hud = nil
        phase = .idle
    }
}
