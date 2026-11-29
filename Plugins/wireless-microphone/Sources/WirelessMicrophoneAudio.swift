import CoreAudio
import Foundation
import UntitledPluginSDK

@MainActor protocol WirelessMicrophoneAudio {
    var inputName: String? { get }
    var isRunning: Bool { get }
    var hasQueuedAudio: Bool { get }
    var routes: [SharingAudioDevice] { get }
    func configure(uid: String?, gain: Double)
    func start() throws
    func append(_ samples: [Int16]) throws
    func stop()
}

extension WirelessMicrophoneAudio {
    var routes: [SharingAudioDevice] { [] }
    func configure(uid: String?, gain: Double) {}
}

@MainActor final class CoreAudioWirelessMicrophone: WirelessMicrophoneAudio {
    private let sink = SharingMicrophoneSink(sampleRate: Double(XiaomiRemoteVoice.sampleRate))

    private var selected: String?
    private var gain = 1.0

    static func supports(_ device: SharingAudioDevice) -> Bool {
        guard device.id != SharingAudioDevices.feedUID else { return false }
        if device.id == SharingAudioDevices.inputUID { return SharingAudioDevices.device(SharingAudioDevices.feedUID) != nil }
        let name = device.name.lowercased()
        let virtual = SharingAudioDevices.number(device.objectID, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual
        let known = name.contains("blackhole") || name.contains("miremotev") || name == "sayall"
        guard virtual || known else { return false }
        return [kAudioDevicePropertyScopeInput, kAudioDevicePropertyScopeOutput].allSatisfy { scope in
            var address = SharingAudioDevices.address(kAudioDevicePropertyStreams, scope: scope), bytes: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device.objectID, &address, 0, nil, &bytes) == noErr && bytes > 0
        }
    }

    var routes: [SharingAudioDevice] { SharingAudioDevices.all().filter(Self.supports) }

    private var route: SharingAudioDevice? {
        guard selected != "" else { return nil }
        if let device = SharingAudioDevices.device(selected ?? SharingAudioDevices.inputUID), Self.supports(device) { return device }
        guard selected == nil else { return nil }
        let available = routes
        return available.count == 1 ? available[0] : nil
    }

    var inputName: String? { route?.name }

    func configure(uid: String?, gain: Double) {
        if uid != selected { stop() }
        selected = uid
        self.gain = min(2, max(0, gain))
    }

    var isRunning: Bool { sink.isRunning }
    var hasQueuedAudio: Bool { sink.hasQueuedAudio }
    func start() throws {
        guard let route else { throw PluginError.invalid("请选择可用的回环音频设备。") }
        try sink.start(outputUID: route.id == SharingAudioDevices.inputUID ? SharingAudioDevices.feedUID : route.id)
    }

    func append(_ samples: [Int16]) throws {
        let scaled = gain == 1 ? samples : samples.map { Int16(clamping: Int(Double($0) * gain)) }
        guard sink.append(scaled) else {
            throw PluginError.invalid("虚拟麦克风路线已断开。检查驱动后请再次按住语音键。")
        }
    }

    func stop() { sink.stop() }
}
