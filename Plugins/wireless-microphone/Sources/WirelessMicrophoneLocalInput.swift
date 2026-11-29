import Combine
import Foundation
import UntitledPluginSDK

@MainActor final class WirelessMicrophoneLocalInput: ObservableObject {
    enum Mode { case idle, tone, microphone }
    @Published private(set) var mode = Mode.idle
    @Published private(set) var level = 0.0
    @Published private(set) var status: String?
    private let capture = SharingMicrophoneCapture()
    private let output: any WirelessMicrophoneAudio
    private var task: Task<Void, Never>?
    var onPCM: (([Int16]) -> Void)?
    private var onEnd: ((Bool) -> Void)?
    private var hasSamples = false

    init(output: any WirelessMicrophoneAudio = CoreAudioWirelessMicrophone()) { self.output = output }

    func startTone(uid: String?, gain: Double) throws {
        stop()
        output.configure(uid: uid, gain: gain)
        try output.start()
        mode = .tone
        status = nil
        task = Task { [weak self] in
            guard let self else { return }
            do {
                for block in 0..<50 {
                    try Task.checkCancellation()
                    let pcm = (0..<320).map { i in Int16(4500 * sin(2 * .pi * 440 * Double(block * 320 + i) / 16_000)) }
                    try self.output.append(pcm)
                    try await Task.sleep(for: .milliseconds(20))
                }
                try await Task.sleep(for: .milliseconds(200))
                self.stop()
                self.status = "已向所选设备发送 1 秒测试音。"
            } catch is CancellationError {} catch { self.stop(); self.status = error.localizedDescription }
        }
    }

    func startMicrophone(settings: XiaomiRemotePreferences, allowed: @escaping () -> Bool,
                         onStart: (Bool) -> Void, onEnd: @escaping (Bool) -> Void) throws {
        stop()
        output.configure(uid: settings.outputUID, gain: settings.gain ?? 1)
        let routeAudio = output.inputName != nil
        do {
            try capture.start(uid: settings.microphoneUID ?? "")
            if routeAudio { try output.start() }
        } catch { stop(); throw error }
        self.onEnd = onEnd
        hasSamples = false
        mode = .microphone
        status = nil
        onStart(routeAudio)
        task = Task { [weak self] in
            guard let self else { return }
            var sum = 0.0, partial = 0
            var lastMeter = ContinuousClock.now
            let deadline = ContinuousClock.now.advanced(by: .seconds(300))
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(30))
                    guard allowed(), self.capture.isRunning, ContinuousClock.now < deadline else {
                        self.stop(); return
                    }
                    var peak = 0
                    for data in self.capture.mailbox.drain() {
                        // The input queue supplies 48 kHz mono; average each triplet for the 16 kHz voice sink.
                        var pcm: [Int16] = []
                        pcm.reserveCapacity(data.count / 12 + 1)
                        data.withUnsafeBytes { bytes in
                            for offset in stride(from: 0, to: data.count - 3, by: 4) {
                                let sample = Float(bitPattern: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                                sum += sample.isFinite ? Double(min(1, max(-1, sample))) : 0
                                partial += 1
                                if partial == 3 {
                                    let value = Int16(clamping: Int(sum * 32767 / 3))
                                    pcm.append(value)
                                    peak = max(peak, abs(Int(value)))
                                    sum = 0; partial = 0
                                }
                            }
                        }
                        if !pcm.isEmpty { self.hasSamples = true; self.onPCM?(pcm) }
                        if routeAudio { try self.output.append(pcm) }
                    }
                    if ContinuousClock.now - lastMeter >= .milliseconds(100) {
                        self.level = Double(peak) / 32768
                        lastMeter = .now
                    }
                }
            } catch is CancellationError {} catch { self.stop(); self.status = error.localizedDescription }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if mode == .microphone { capture.stop() }
        output.stop()
        let finish = onEnd
        onEnd = nil
        finish?(hasSamples)
        hasSamples = false
        level = 0
        mode = .idle
    }
}
