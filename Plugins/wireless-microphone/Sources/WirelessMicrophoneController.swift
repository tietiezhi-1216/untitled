import AppKit
import Combine
import Foundation
import UntitledPluginSDK

@MainActor package final class WirelessMicrophoneController: ObservableObject {
    static let pluginID = "com.untitled.wireless-microphone"

    enum Connection: Equatable {
        case idle, discovering, choosing, pairing(String), systemPairing(String), connecting(String), connected(String)
    }

    @Published private(set) var connection: Connection = .idle
    @Published private(set) var connectionProgress: XiaomiRemoteConnectionProgress = .bluetooth
    @Published private(set) var devices: [XiaomiVoiceRemote] = []
    @Published private(set) var pairingCode: XiaomiRemotePairingCode?
    @Published private(set) var systemPairingRemote: XiaomiVoiceRemote?
    @Published private(set) var issue: String?
    @Published private(set) var outputIssue: String?
    @Published private(set) var inputName: String?
    enum VoiceStatus { case idle, opening, receiving }

    @Published private(set) var voiceStatus: VoiceStatus = .idle
    @Published private(set) var didReceiveVoice = false
    var isTalking: Bool { voiceStatus == .receiving }
    @Published private(set) var level: Double = 0

    var isRunning: Bool { connection != .idle || localInput.mode != .idle }
    var isAllowed: () -> Bool = { false }
    var requireBluetooth: () throws -> Void = { throw PluginError.invalid("请先启用无线麦。") }
    var openBluetoothSettings: () -> Bool = {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") else { return false }
        return NSWorkspace.shared.open(url)
    }

    let recordings = WirelessMicrophoneRecordings()
    @Published private(set) var manualSession = false
    let agentAccess = WirelessMicrophoneAgentAccess()
    let journal = WirelessMicrophoneJournal()
    let localInput = WirelessMicrophoneLocalInput()
    @Published private(set) var routes: [SharingAudioDevice] = []
    @Published private(set) var hardwareInputs: [SharingAudioDevice] = []
    @Published private(set) var battery: Int?
    private var activeDevice: UUID?
    private var reconnectTarget: String?
    struct VoiceReport: Equatable {
        var keyObserved = false
        var requestedOpen = false
        var streamStarted = false
        var samples = 0
        var packets = 0
        var peak = 0.0
    }
    @Published private(set) var voiceReport = VoiceReport()
    private var receivedPackets = 0
    private var highestLevel = 0.0
    private var decodedSamples = 0
    private var shortcutOwner: UUID?
    private var localCaptureBegan: Date?
    let controls: XiaomiRemoteControls
    private let link: any XiaomiRemoteLink
    private let output: any WirelessMicrophoneAudio
    private var connectionDeadline: Task<Void, Never>?
    private var voiceOpenDeadline: Task<Void, Never>?
    private var voiceWatchdog: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var lifecycle: [AnyCancellable] = []
    private var frameBytes: Int?
    private var streamID: UInt8?
    private var decoder: XiaomiVoiceDecoder?
    private var initialSync: (predictor: Int16, step: Int, time: ContinuousClock.Instant)?
    private var lastPacket: ContinuousClock.Instant?
    private var lastLevel: ContinuousClock.Instant?
    private var peak = 0
    private var shouldFeed = false

    init(link: any XiaomiRemoteLink = XiaomiRemoteBluetooth(),
         output: any WirelessMicrophoneAudio = CoreAudioWirelessMicrophone(),
         controls: XiaomiRemoteControls = .init()) {
        self.link = link
        self.output = output
        self.controls = controls
        link.onEvent = { [weak self] event in self?.receive(event) }
        localInput.onPCM = { [weak self] samples in self?.recordings.append(samples) }
        controls.onLongRecording = { [weak self] in try self?.toggleRemoteSession() }
        controls.onAction = { [weak self] action in self?.journal.action(action) }
        controls.onPress = { [weak self] button in self?.journal.keyDown(button) }
        controls.onVoicePress = { [weak self] in
            self?.voiceReport = VoiceReport(keyObserved: true)
            self?.openRequestedVoice()
        }
        controls.onVoiceRelease = { [weak self] in self?.releaseRequestedVoice() }
    }

    func discover() throws {
        guard isAllowed() else { throw PluginError.invalid("请先安装并启用无线麦。") }
        guard connection == .idle || connection == .choosing else { return }
        try requireBluetooth()
        issue = nil
        systemPairingRemote = nil
        connection = .discovering
        if lifecycle.isEmpty { observeSessionEnd() }
        scheduleConnectionDeadline(after: .seconds(20)) { controller in
            controller.link.stopDiscovery()
            controller.connection = .choosing
        }
        link.discover()
    }

    func reconnect(_ remembered: XiaomiRememberedDevice) throws {
        guard connection == .idle || connection == .choosing else { return }
        try discover()
        reconnectTarget = remembered.id
        if let match = devices.first(where: { !$0.needsPairing && XiaomiRememberedDevice.key($0.id) == remembered.id }) {
            try connect(match.id)
        }
    }

    func connect(_ id: UUID) throws {
        guard isAllowed(), connection == .discovering || connection == .choosing,
              let device = devices.first(where: { $0.id == id }) else { return }
        try requireBluetooth()
        issue = nil
        activeDevice = id
        reconnectTarget = nil
        if device.needsPairing {
            beginPairing(named: device.name)
        } else {
            connectVoice(named: device.name)
        }
        do { try link.connect(id) }
        catch { stop(); throw error }
    }

    func confirmPairingCode(_ confirmed: Bool) throws {
        guard isAllowed(), case .pairing = connection, case .compare = pairingCode else { return }
        try requireBluetooth()
        link.confirmPairingCode(confirmed)
        pairingCode = nil
        if !confirmed { stop() }
    }

    func pairInSystem() throws {
        guard isAllowed(), connection == .idle, let remote = systemPairingRemote else { return }
        try requireBluetooth()
        guard openBluetoothSettings() else { throw PluginError.invalid("无法打开 macOS 蓝牙设置。") }
        issue = nil
        connection = .systemPairing(remote.name)
        observeSessionEnd()
        scheduleConnectionDeadline(after: .seconds(50)) { controller in
            controller.offerSystemPairing(remote, issue: "等待 macOS 配对超时。请在蓝牙中确认连接后重试。")
        }
        link.waitForSystemPairing(remote)
    }

    private func offerSystemPairing(_ remote: XiaomiVoiceRemote, issue: String) {
        stop(reason: issue)
        systemPairingRemote = remote
    }

    private func beginPairing(named name: String) {
        pairingCode = nil
        connection = .pairing(name)
        scheduleConnectionDeadline(after: .seconds(35)) { controller in
            controller.stop(reason: "配对超时。请让遥控器重新进入配对模式再重试。")
        }
    }

    private func connectVoice(named name: String) {
        pairingCode = nil
        connection = .connecting(name)
        showProgress(.bluetooth)
    }

    private func showProgress(_ progress: XiaomiRemoteConnectionProgress) {
        connectionProgress = progress
        let timeout: Duration
        switch progress {
        case .lookingForPairing: timeout = .seconds(10)
        case .bluetooth: timeout = .seconds(8)
        case .voiceServices: timeout = .seconds(12)
        case .capabilities: timeout = .seconds(7)
        }
        scheduleConnectionDeadline(after: timeout) { controller in
            controller.stop(reason: progress.timeout)
        }
    }

    func stop(reason: String? = nil) {
        connectionDeadline?.cancel()
        connectionDeadline = nil
        closeRemoteStream()
        endVoice(drain: false)
        localInput.stop()
        shortcutOwner = nil
        journal.stop()
        recordings.stopPlayback()
        manualSession = false
        controls.setConnected(false)
        battery = nil
        activeDevice = nil
        reconnectTarget = nil
        link.stop()
        lifecycle.removeAll()
        frameBytes = nil
        didReceiveVoice = false
        devices = []
        pairingCode = nil
        systemPairingRemote = nil
        connection = .idle
        issue = reason
        outputIssue = nil
    }

    func refreshAudioDevice() {
        let newRoutes = output.routes
        if routes != newRoutes { routes = newRoutes }
        let hardware = SharingAudioDevices.hardwareInputs()
        if hardwareInputs != hardware { hardwareInputs = hardware }
        refreshRoute()
    }

    private func refreshRoute() {
        output.configure(uid: controls.preferences.outputUID, gain: controls.preferences.gain ?? 1)
        let name = output.inputName
        if inputName != name { inputName = name }
        outputIssue = nil
    }

    func setRoute(_ uid: String?) throws {
        guard voiceStatus == .idle, localInput.mode == .idle else { throw PluginError.invalid("请先结束当前音频会话。") }
        try controls.change { $0.outputUID = uid }
        refreshRoute()
    }

    func setGain(_ value: Double) throws {
        try controls.change { $0.gain = value }
        refreshRoute()
    }

    func startTone() throws {
        guard isAllowed(), voiceStatus == .idle, localInput.mode == .idle else { return }
        if lifecycle.isEmpty { observeSessionEnd() }
        try localInput.startTone(uid: controls.preferences.outputUID, gain: controls.preferences.gain ?? 1)
    }

    func startLocalMic(owner: UUID? = nil) throws {
        guard isAllowed(), voiceStatus == .idle, localInput.mode == .idle else { return }
        try controls.require(.microphone)
        if lifecycle.isEmpty { observeSessionEnd() }
        try localInput.startMicrophone(settings: controls.preferences, allowed: { [weak self] in
            self?.isAllowed() == true && self?.controls.authorized(.microphone) == true
        }, onStart: { [weak self] routed in
            guard let self else { return }
            self.localCaptureBegan = .now
            self.recordings.begin()
            if routed { self.startVoiceDestination(source: "macMicrophone") }
        }, onEnd: { [weak self] samples in
            guard let self else { return }
            self.controls.releaseVoiceShortcut()
            self.journal.finishCapture(hasAudio: samples)
            self.recordings.finish(save: samples)
            if samples, let began = self.localCaptureBegan { self.journal.voiceFinished(seconds: Date().timeIntervalSince(began)) }
            self.localCaptureBegan = nil
            self.shortcutOwner = nil
        })
        shortcutOwner = owner
    }

    func stopLocalMic(owner: UUID? = nil) {
        if owner == nil || owner == shortcutOwner { localInput.stop() }
    }

    func toggleRemoteSession() throws {
        guard isAllowed(), case .connected = connection, controls.preferences.experimentalOpen == true else {
            throw PluginError.invalid("请连接遥控器并在「连接与语音」启用实验性手动开麦。")
        }
        if manualSession {
            closeRemoteStream()
            endVoice(drain: true)
            manualSession = false
        } else if voiceStatus == .idle {
            openRequestedVoice()
            manualSession = voiceStatus == .opening
        }
    }

    private func startVoiceDestination(source: String) {
        if controls.preferences.voiceShortcut != .none {
            journal.startCapture(source: source) { [weak self] in self?.isAllowed() == true && self?.controls.authorized(.accessibility) == true }
        }
        controls.pressVoiceShortcut()
    }

    private func receive(_ event: XiaomiRemoteLinkEvent) {
        guard connection != .idle else { return }
        guard isAllowed() else { stop(); return }
        switch event {
        case .devices(let devices):
            if connection == .discovering {
                self.devices = devices
                if let id = reconnectTarget, let remote = devices.first(where: { XiaomiRememberedDevice.key($0.id) == id && !$0.needsPairing }) {
                    do { try connect(remote.id) } catch { stop(reason: error.localizedDescription) }
                }
            }
        case .progress(let progress):
            if case .connecting = connection { showProgress(progress) }
        case .startingPairing:
            switch connection {
            case .connecting(let name), .pairing(let name): beginPairing(named: name)
            default: break
            }
        case .pairingCode(let code):
            if case .pairing = connection { pairingCode = code }
        case .systemPairingRequired(let remote, let message):
            offerSystemPairing(remote, issue: message)
        case .connectingVoice:
            switch connection {
            case .pairing(let name), .systemPairing(let name):
                systemPairingRemote = nil
                connectVoice(named: name)
            default: break
            }
        case .choosePairedRemote(let devices, let message):
            switch connection {
            case .pairing, .systemPairing: break
            default: return
            }
            connectionDeadline?.cancel()
            connectionDeadline = nil
            pairingCode = nil
            systemPairingRemote = nil
            self.devices = devices
            issue = message
            connection = .choosing
        case .linkedDevice(let id): activeDevice = id
        case .battery(let value): battery = value
        case .subscribed:
            guard case .connecting = connection else { return }
            showProgress(.capabilities)
            do { try link.send(XiaomiRemoteVoice.getCapabilities) }
            catch { stop(reason: error.localizedDescription) }
        case .control(let data):
            guard let control = XiaomiRemoteVoice.control(data) else { return }
            handleControl(control)
        case .audio(let data):
            receiveAudio(data)
        case .failed(let message):
            let lost: UUID?
            if case .connected = connection, controls.preferences.reconnectAfterLoss == true { lost = activeDevice }
            else { lost = nil }
            stop(reason: message)
            if let lost {
                reconnectTarget = XiaomiRememberedDevice.key(lost)
                do { try discover() } catch { stop(reason: error.localizedDescription) }
            }
        }
    }

    private func handleControl(_ event: XiaomiRemoteVoice.Event) {
        switch event {
        case .capabilities(let size):
            guard case .connecting(let name) = connection, connectionProgress == .capabilities else { return }
            connectionDeadline?.cancel()
            connectionDeadline = nil
            frameBytes = size
            connection = .connected(name)
            if let activeDevice {
                let entry = XiaomiRememberedDevice(id: XiaomiRememberedDevice.key(activeDevice), name: String(name.prefix(80)))
                if controls.preferences.rememberedDevices?.first?.id != entry.id {
                    do { try controls.change { prefs in
                        prefs.rememberedDevices = [entry] + Array((prefs.rememberedDevices ?? []).filter { $0.id != entry.id }.prefix(11))
                    } } catch { issue = "设备已连接，本机未能保存重连记录。" }
                }
            }
            controls.setConnected(true)
            refreshAudioDevice()
        case .incompatibleCapabilities:
            if case .connecting = connection { stop(reason: "遥控器语音格式不兼容。请使用小米蓝牙遥控器 2 或 2 Pro。") }
        case .requestOpen:
            if voiceStatus == .idle { voiceReport = VoiceReport(keyObserved: true) }
            openRequestedVoice()
        case .openRejected:
            guard voiceStatus == .opening else { return }
            endVoice(drain: false)
            issue = "遥控器没有接受语音键的开麦请求。请松开语音键再试。"
        case .start(let reason, let codec, let stream):
            guard case .connected = connection, let frameBytes, streamID != stream else { return }
            let isHold = reason == 0x03 && (1...0x80).contains(stream)
            let isRequested = voiceStatus == .opening && (reason == 0x00 || reason == 0x03)
            guard codec == XiaomiRemoteVoice.codec16k, isHold || isRequested else {
                try? link.send(XiaomiRemoteVoice.close(stream: stream))
                if streamID == nil {
                    endVoice(drain: false)
                    issue = "遥控器未进入按住说话模式。请松开语音键再试。"
                }
                return
            }
            beginVoice(stream: stream, frameBytes: frameBytes)
        case .stop:
            endVoice(drain: true)
        case .sync(let codec, let predictor, let step):
            guard case .connected = connection else { return }
            guard codec == XiaomiRemoteVoice.codec16k else {
                if streamID != nil { interruptVoice("遥控器更改了音频格式。请松开并重新按住语音键。") }
                return
            }
            if streamID != nil {
                decoder?.synchronize(predictor: predictor, step: step)
            } else {
                initialSync = (predictor, step, .now)
            }
        }
    }

    private func openRequestedVoice() {
        guard case .connected = connection, voiceStatus == .idle, frameBytes != nil else { return }
        do { try link.send(XiaomiRemoteVoice.open) }
        catch { issue = error.localizedDescription; return }

        // Answer one request sent by the remote's voice key. A late response cannot open another session.
        issue = nil
        voiceStatus = .opening
        voiceReport.requestedOpen = true
        voiceOpenDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard let self, self.voiceStatus == .opening else { return }
            self.interruptVoice("已收到语音键，遥控器未开始发送音频。请松开再试。")
        }
    }

    private func releaseRequestedVoice() {
        guard voiceStatus != .idle else { return }
        closeRemoteStream()
        endVoice(drain: true)
    }

    private func beginVoice(stream: UInt8, frameBytes: Int) {
        localInput.stop()
        let wasOpening = voiceStatus == .opening
        let manual = manualSession
        let sync = initialSync
        endVoice(drain: true)
        drainTask?.cancel()
        drainTask = nil
        controls.releaseVoiceShortcut()
        let now = ContinuousClock.now
        var decoder = XiaomiVoiceDecoder(frameBytes: frameBytes)
        if let sync, now - sync.time < .seconds(1) {
            decoder.synchronize(predictor: sync.predictor, step: sync.step)
        }
        self.decoder = decoder
        streamID = stream
        lastPacket = now
        lastLevel = nil
        issue = nil
        refreshRoute()
        shouldFeed = inputName != nil
        if shouldFeed { startVoiceDestination(source: "xiaomiRemote") }
        else { output.stop() }
        if !wasOpening { voiceReport = VoiceReport(keyObserved: true) }
        voiceReport.streamStarted = true
        voiceStatus = .receiving
        manualSession = manual
        recordings.begin()

        voiceWatchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) }
                catch { return }
                guard let self, let lastPacket = self.lastPacket else { return }
                self.controls.validateHeldVoiceShortcut()
                let tick = ContinuousClock.now
                if tick - lastPacket >= .seconds(2) || tick - now >= .seconds(self.manualSession ? 300 : 65) {
                    self.interruptVoice("语音已停止。请松开并重新按住遥控器语音键。")
                    return
                }
            }
        }
    }

    private func receiveAudio(_ data: Data) {
        guard streamID != nil, !data.isEmpty, data.count <= 512 else { return }
        lastPacket = .now
        receivedPackets += 1
        guard let samples = decoder?.append(data), !samples.isEmpty else { return }
        if decodedSamples == 0 { journal.keyDown(.voice) }
        decodedSamples += samples.count
        recordings.append(samples)
        if !didReceiveVoice { didReceiveVoice = true }
        for sample in samples { peak = max(peak, abs(Int(sample))) }
        highestLevel = max(highestLevel, Double(peak) / 32768)
        let now = ContinuousClock.now
        if lastLevel.map({ now - $0 >= .milliseconds(100) }) ?? true {
            level = Double(peak) / 32_768
            peak = 0
            lastLevel = now
        }
        guard shouldFeed else { return }
        do {
            if !output.isRunning { try output.start() }
            try output.append(samples)
        } catch {
            shouldFeed = false
            output.stop()
            controls.releaseVoiceShortcut()
            outputIssue = error.localizedDescription
        }
    }

    private func interruptVoice(_ message: String) {
        closeRemoteStream()
        endVoice(drain: false)
        issue = message
    }

    private func closeRemoteStream() {
        let stream = streamID ?? (voiceStatus == .opening ? XiaomiRemoteVoice.requestedStream : nil)
        if let stream { try? link.send(XiaomiRemoteVoice.close(stream: stream)) }
    }

    private func endVoice(drain: Bool) {
        voiceOpenDeadline?.cancel()
        voiceOpenDeadline = nil
        if voiceStatus == .receiving {
            voiceReport.samples = decodedSamples
            voiceReport.packets = receivedPackets
            voiceReport.peak = highestLevel
            recordings.finish(save: decodedSamples > 0)
            journal.voiceFinished(seconds: Double(decodedSamples) / Double(XiaomiRemoteVoice.sampleRate))
            journal.finishCapture(hasAudio: drain && decodedSamples > 0 && shouldFeed)
        }
        decodedSamples = 0
        receivedPackets = 0
        highestLevel = 0
        manualSession = false
        if voiceStatus != .idle { voiceStatus = .idle }
        voiceWatchdog?.cancel()
        voiceWatchdog = nil
        streamID = nil
        decoder = nil
        initialSync = nil
        lastPacket = nil
        lastLevel = nil
        peak = 0
        shouldFeed = false
        if level != 0 { level = 0 }
        if drain, output.hasQueuedAudio {
            // A short utterance can still have its entire PCM payload in the playback queue at release.
            guard drainTask == nil else { return }
            drainTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(260)) }
                catch { return }
                self?.output.stop()
                self?.controls.releaseVoiceShortcut()
                self?.drainTask = nil
            }
        } else {
            drainTask?.cancel()
            drainTask = nil
            output.stop()
            controls.releaseVoiceShortcut()
        }
    }

    private func scheduleConnectionDeadline(after duration: Duration, action: @escaping (WirelessMicrophoneController) -> Void) {
        connectionDeadline?.cancel()
        connectionDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: duration) }
            catch { return }
            guard let self else { return }
            self.connectionDeadline = nil
            action(self)
        }
    }

    private func observeSessionEnd() {
        let center = NSWorkspace.shared.notificationCenter
        let notifications = [center.publisher(for: NSWorkspace.willSleepNotification),
                             center.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
                             DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsLocked"))]
        lifecycle = notifications.map { publisher in
            publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.stop(reason: "Mac 已睡眠或锁定。解锁后请重新连接遥控器。") }
            }
        }
    }
}
