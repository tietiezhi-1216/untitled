import CoreBluetooth
import Foundation
import Testing

import UntitledPluginSDK
@testable import UntitledHost
@testable import UntitledPluginSharing
@testable import UntitledComposition

@Suite(.serialized) struct WirelessMicrophoneTests {
    @Test func recognizesSupportedRemoteNames() {
        for name in ["MI RC", "Xiaomi Bluetooth Remote 2", "Xiaomi Bluetooth Remote 2 Pro",
                     "Xiaomi Bluetooth Remote Control 2", " 小米蓝牙语音遥控器 "] {
            #expect(XiaomiVoiceRemote.supportedName(name) != nil)
        }
        for name in [nil, "Mi Box", "Xiaomi Bluetooth Remote", "MI RC (unknown clone)"] {
            #expect(XiaomiVoiceRemote.supportedName(name) == nil)
        }
    }

    @Test func pairsOnlyAnUnambiguousMatchFromTheCurrentSearch() {
        let scanned = XiaomiVoiceRemote(id: UUID(), name: "MI RC")
        let pairing = XiaomiVoiceRemote(id: UUID(), name: "mi rc", needsPairing: true)
        let other = XiaomiVoiceRemote(id: UUID(), name: "Xiaomi Bluetooth Remote 2 Pro", needsPairing: true)
        let duplicate = XiaomiVoiceRemote(id: UUID(), name: "MI RC", needsPairing: true)

        #expect(scanned.pairingCandidate(among: [pairing, other], direct: [scanned]) == pairing)
        #expect(scanned.pairingCandidate(among: [pairing, duplicate], direct: [scanned]) == nil)
        #expect(scanned.pairingCandidate(among: [pairing], direct: [scanned, duplicate]) == nil)
        #expect(scanned.pairingCandidate(among: [other], direct: [scanned]) == nil)
    }

    @Test @MainActor func reportsLinkEncryptionSeparatelyFromVoiceSetup() {
        for code in [CBError.Code.encryptionTimedOut, .peerRemovedPairingInformation] {
            let error = NSError(domain: CBError.errorDomain, code: code.rawValue)
            #expect(XiaomiRemoteBluetooth.connectionMessage(for: error).contains("蓝牙加密"))
        }
        #expect(XiaomiRemoteBluetooth.connectionMessage(for: nil).contains("蓝牙握手"))
        #expect(XiaomiRemoteConnectionProgress.voiceServices.timeout.contains("语音服务"))
        #expect(XiaomiRemoteConnectionProgress.capabilities.timeout.contains("语音协商"))
    }

    @Test func negotiatesBoundedAtvvAndDecodesHighNibbleFirst() {
        #expect(XiaomiRemoteVoice.getCapabilities == Data([0x0A, 1, 0, 0, 3, 3]))
        #expect(XiaomiRemoteVoice.control(Fixture.capabilities) == .capabilities(frameBytes: 120))
        #expect(XiaomiRemoteVoice.control(Data([0x0B, 1, 0, 0, 2, 0, 120, 0, 0])) == .capabilities(frameBytes: 120))
        #expect(XiaomiRemoteVoice.control(Data([0x0B, 1, 0, 1, 3, 0, 120])) == .incompatibleCapabilities)
        #expect(XiaomiRemoteVoice.control(Data([0x0B, 1, 0, 2, 3, 0xFF, 0xFF])) == .incompatibleCapabilities)
        #expect(XiaomiRemoteVoice.control(Data([0x04, 3])) == nil)
        #expect(XiaomiRemoteVoice.control(Data([0x0A, 2, 0, 0, 0, 0, 89])) == nil)

        var decoder = XiaomiVoiceDecoder(frameBytes: 2)
        #expect(decoder.append(Data([0x7F])).isEmpty)
        let samples = decoder.append(Data([0]))
        #expect(Array(samples.prefix(2)) == [11, -19])
        #expect(samples.count == 4)
        #expect(decoder.append(Data(repeating: 0, count: 513)).isEmpty)
        _ = decoder.append(Data([0x77]))
        decoder.synchronize(predictor: -300, step: 0)
        #expect(decoder.append(Data([0])).isEmpty)
        #expect(decoder.append(Data([0])) == [-300, -300, -300, -300])
    }

    @Test @MainActor func onlyThePhysicalHoldAcceptsAudioAndReleaseKeepsTheTail() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.connect()
        let link = fixture.link
        let controller = fixture.controller
        let output = fixture.output

        #expect(controller.connection == .connected("Xiaomi Bluetooth Remote 2 Pro"))
        #expect(link.writes == [XiaomiRemoteVoice.getCapabilities])
        link.emit(.audio(Fixture.frame))
        #expect(output.starts == 0)

        link.emit(.control(Data([0x0A, 2, 0, 0, 0xFC, 0x18, 0])))
        link.emit(.control(Fixture.hold))
        #expect(controller.isTalking)
        #expect(output.starts == 0)
        link.emit(.audio(Data(Fixture.frame.prefix(40))))
        #expect(output.samples.isEmpty)
        link.emit(.audio(Data(Fixture.frame.dropFirst(40))))
        #expect(output.samples == Array(repeating: -1000, count: 240))
        #expect(controller.level > 0)

        link.emit(.control(Data([0, 2])))
        #expect(!controller.isTalking && controller.level == 0)
        #expect(output.isRunning)
        #expect(output.hasQueuedAudio)
        let spoken = output.samples
        link.emit(.audio(Fixture.frame))
        #expect(output.samples == spoken)
        try await wait { !output.isRunning }
        #expect(output.starts == 1 && output.stops == 1)
        #expect(link.writes == [XiaomiRemoteVoice.getCapabilities])
    }

    @Test @MainActor func rejectsUnnegotiatedAudioAndWorksAsAMeterWithoutTheDriver() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.output.inputName = nil
        try fixture.connect()
        fixture.link.emit(.control(Data([4, 1, 2, 2])))
        fixture.link.emit(.audio(Fixture.frame))
        #expect(!fixture.controller.isTalking && fixture.output.samples.isEmpty)
        #expect(fixture.link.writes.last == XiaomiRemoteVoice.close(stream: 2))

        fixture.link.emit(.control(Fixture.hold))
        fixture.link.emit(.audio(Data(repeating: 0x77, count: 120)))
        #expect(fixture.controller.isTalking && fixture.controller.level > 0)
        #expect(fixture.controller.inputName == nil && fixture.output.starts == 0)
        fixture.link.emit(.failed("Transport disconnected"))
        #expect(fixture.controller.connection == .idle && !fixture.controller.isTalking)
        #expect(fixture.link.stops == 1)
    }

    @Test @MainActor func firmwareVoiceRequestOpensOnlyOneStreamAndDoesNotReopenAfterRelease() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.connect()
        let link = fixture.link
        let controller = fixture.controller
        let requestedStart = Data([0x04, 0, 2, 0])

        link.emit(.control(requestedStart))
        #expect(!controller.isTalking)
        #expect(link.writes.last == XiaomiRemoteVoice.close(stream: 0))
        link.emit(.control(Data([0x08])))
        link.emit(.control(Data([0x08])))
        #expect(controller.voiceStatus == .opening)
        #expect(link.writes.filter { $0 == Data([0x0C, 0]) }.count == 1)
        link.emit(.control(requestedStart))
        link.emit(.audio(Data(repeating: 0x77, count: 120)))
        #expect(controller.isTalking && controller.level > 0 && controller.didReceiveVoice)

        link.emit(.control(Data([0x00, 0x02])))
        #expect(!controller.isTalking && controller.didReceiveVoice)
        link.emit(.control(requestedStart))
        #expect(!controller.isTalking)
        #expect(link.writes.last == XiaomiRemoteVoice.close(stream: 0))
    }

    @Test(arguments: [false, true]) @MainActor func onlyExplicitMappingCapturesTheRemoteAndConfigurationSurvivesDisconnect(shared: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let controls = fixture.controller.controls
        let input = fixture.remoteInput
        let output = fixture.remoteKeys
        try controls.setBinding(.init(action: .mute), button: .back, gesture: .tap)
        try controls.setBinding(.init(action: .playPause), button: .confirm, gesture: .doubleTap)
        try fixture.connect()
        #expect(input.starts == 0)
        try controls.setMappingEnabled(true)
        #expect(input.starts == 1 && controls.inputState == .active)
        if shared { input.onState?(.shared) }

        input.emit([.back])
        input.emit([.back])
        #expect(controls.pressed == [.back] && output.actions == [.mute])
        input.emit([])
        input.emit([.confirm])
        input.emit([])
        #expect(output.actions == [.mute])
        input.emit([.confirm])
        input.emit([])
        #expect(output.actions == [.mute, .playPause])
        fixture.controller.stop()
        #expect(controls.inputState == .off && controls.pressed.isEmpty)
        input.emit([.back])
        #expect(output.actions == [.mute, .playPause])

        let path = fixture.store.pluginPreferencesDirectory.appendingPathComponent(fixture.manifest.id + ".remote-controls.json")
        let stored = try JSONDecoder().decode(XiaomiRemotePreferences.self, from: Data(contentsOf: path))
        #expect(stored.mappingEnabled && stored[.back][.tap].action == .mute)
    }

    @Test @MainActor func remoteReleaseAndDisconnectReleaseTheConfiguredVoiceModifier() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.connect()
        try fixture.controller.controls.setMappingEnabled(true)
        try fixture.controller.controls.setVoiceShortcut(.rightOption)

        fixture.remoteInput.emit([.voice])
        fixture.link.emit(.control(Data([0x08])))
        fixture.link.emit(.control(Data([0x04, 0, 2, 0])))
        fixture.link.emit(.audio(Fixture.frame))
        #expect(fixture.remoteKeys.pressed == [.rightOption])
        fixture.remoteInput.emit([])
        #expect(fixture.link.writes.last == XiaomiRemoteVoice.close(stream: 0))
        #expect(!fixture.controller.isTalking)
        try await wait { fixture.remoteKeys.released == [.rightOption] }

        fixture.link.emit(.control(Fixture.hold))
        #expect(fixture.remoteKeys.pressed == [.rightOption, .rightOption])
        fixture.controller.stop()
        #expect(fixture.remoteKeys.released == [.rightOption, .rightOption])
    }

    @Test func remoteReportUsesOnlyTheDocumentedKeyboardCollection() {
        let payload: [UInt8] = [1, 0x28, 0, 0x3E, 0, 0, 0]
        #expect(payload.withUnsafeBufferPointer { XiaomiRemoteButton.buttons(reportID: 1, data: $0) } == [.confirm, .voice])
        #expect(payload.withUnsafeBufferPointer { XiaomiRemoteButton.buttons(reportID: 2, data: $0) } == nil)
        let compact: [UInt8] = [0x3E, 0]
        #expect(compact.withUnsafeBufferPointer { XiaomiRemoteButton.buttons(reportID: 1, data: $0) } == [.voice])
        let incomplete: [UInt8] = [0x3E, 0, 0]
        #expect(incomplete.withUnsafeBufferPointer { XiaomiRemoteButton.buttons(reportID: 1, data: $0) } == nil)
        let released = Array(repeating: UInt8(0), count: 6)
        #expect(released.withUnsafeBufferPointer { XiaomiRemoteButton.buttons(reportID: 1, data: $0) } == [])
    }

    @Test @MainActor func firstPairingWaitsForTheUserAndThenNegotiatesVoice() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let link = fixture.link
        let remote = XiaomiVoiceRemote(id: UUID(), name: "MI RC", needsPairing: true)

        try controller.discover()
        link.emit(.devices([remote]))
        try controller.connect(remote.id)
        #expect(controller.connection == .pairing("MI RC"))
        #expect(link.connectedID == remote.id)

        link.emit(.pairingCode(.compare(27)))
        #expect(controller.pairingCode?.digits == "000027")
        #expect(link.confirmations.isEmpty)
        link.emit(.subscribed)
        #expect(link.writes.isEmpty)
        try controller.confirmPairingCode(true)
        #expect(link.confirmations == [true])
        #expect(controller.pairingCode == nil)
        link.emit(.connectingVoice)
        #expect(controller.connection == .connecting("MI RC"))
        link.emit(.subscribed)
        link.emit(.control(Fixture.capabilities))
        #expect(controller.connection == .connected("MI RC"))
        #expect(link.writes == [XiaomiRemoteVoice.getCapabilities])
    }

    @Test @MainActor func cancelPairingClearsTheCodeAndAmbiguousPairingLetsTheUserChoose() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let link = fixture.link
        let remote = XiaomiVoiceRemote(id: UUID(), name: "MI RC", needsPairing: true)

        try controller.discover()
        link.emit(.devices([remote]))
        try controller.connect(remote.id)
        link.emit(.pairingCode(.compare(123456)))
        try controller.confirmPairingCode(false)
        #expect(link.confirmations == [false])
        #expect(controller.connection == .idle && controller.pairingCode == nil)
        link.emit(.pairingCode(.compare(888888)))
        #expect(controller.pairingCode == nil)

        try controller.discover()
        link.emit(.devices([remote]))
        try controller.connect(remote.id)
        link.emit(.choosePairedRemote([fixture.device], "Choose a remote"))
        #expect(controller.devices == [fixture.device])
        #expect(controller.connection == .choosing)
        #expect(link.writes.isEmpty)
        try controller.connect(fixture.device.id)
        #expect(link.connectedID == fixture.device.id)
    }

    @Test @MainActor func prioritizesPairingBeforeVoiceAndIgnoresEarlyCapabilities() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let link = fixture.link
        let remote = XiaomiVoiceRemote(id: UUID(), name: "MI RC")

        try controller.discover()
        link.emit(.devices([remote]))
        try controller.connect(remote.id)
        link.emit(.progress(.lookingForPairing))
        #expect(controller.connectionProgress == .lookingForPairing)
        link.emit(.control(Fixture.capabilities))
        #expect(controller.connection == .connecting("MI RC"))

        link.emit(.startingPairing)
        #expect(controller.connection == .pairing("MI RC"))
        link.emit(.connectingVoice)
        link.emit(.progress(.voiceServices))
        #expect(controller.connectionProgress == .voiceServices)
        #expect(link.writes.isEmpty)
        link.emit(.subscribed)
        #expect(controller.connectionProgress == .capabilities)
        link.emit(.control(Fixture.capabilities))
        #expect(controller.connection == .connected("MI RC"))
    }

    @Test @MainActor func offersSystemPairingOnlyAfterFailureAndResumesVoiceAfterPairing() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let link = fixture.link
        let remote = XiaomiVoiceRemote(id: UUID(), name: "MI RC")
        var settingsOpened = 0
        controller.openBluetoothSettings = {
            settingsOpened += 1
            return true
        }

        try controller.discover()
        link.emit(.devices([remote]))
        try controller.connect(remote.id)
        link.emit(.systemPairingRequired(remote, "Pairing required"))
        #expect(controller.connection == .idle)
        #expect(controller.systemPairingRemote == remote)
        #expect(settingsOpened == 0)

        try controller.pairInSystem()
        #expect(settingsOpened == 1)
        #expect(link.systemPairingRemote == remote)
        #expect(controller.connection == .systemPairing("MI RC"))
        link.emit(.subscribed)
        #expect(link.writes.isEmpty)

        link.emit(.connectingVoice)
        link.emit(.subscribed)
        link.emit(.control(Fixture.capabilities))
        #expect(controller.connection == .connected("MI RC"))
        #expect(controller.systemPairingRemote == nil)
        #expect(link.writes == [XiaomiRemoteVoice.getCapabilities])
    }

    @Test @MainActor func systemPairingRetainsRecoveryAfterLaunchFailureAndCanBeCancelled() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let link = fixture.link
        let remote = XiaomiVoiceRemote(id: UUID(), name: "MI RC")
        try controller.discover()
        link.emit(.devices([remote]))
        try controller.connect(remote.id)
        link.emit(.systemPairingRequired(remote, "Pairing required"))
        controller.openBluetoothSettings = { false }
        #expect(throws: PluginError.self) { try controller.pairInSystem() }
        #expect(controller.systemPairingRemote == remote)
        #expect(link.systemPairingRemote == nil)

        controller.openBluetoothSettings = { true }
        try controller.pairInSystem()
        controller.stop()
        link.emit(.connectingVoice)
        #expect(controller.connection == .idle)
        #expect(controller.systemPairingRemote == nil)
        #expect(link.systemPairingRemote == nil)
        #expect(link.writes.isEmpty)
    }

    @Test @MainActor func permissionGateAndPluginDisableCloseTheRemoteStream() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.driver.state = .denied
        #expect(throws: HostPermissionError.self) {
            try fixture.toggle()
        }
        #expect(fixture.link.discoveries == 0)
        #expect(fixture.store.permissions.pendingRequest?.permissions == [.bluetooth])
        #expect(fixture.store.permissions.pendingRequest?.pluginID == fixture.manifest.id)
        fixture.driver.state = .authorized
        try fixture.connect()
        fixture.link.emit(.control(Fixture.hold))
        fixture.link.emit(.audio(Fixture.frame))
        #expect(fixture.output.isRunning)

        fixture.store.setEnabled(false, pluginID: fixture.manifest.id)
        #expect(fixture.controller.connection == .idle)
        #expect(!fixture.output.isRunning)
        #expect(fixture.link.writes.last == XiaomiRemoteVoice.close(stream: 1))
        fixture.link.emit(.control(Fixture.hold))
        fixture.link.emit(.audio(Fixture.frame))
        #expect(fixture.output.starts == 1)
        #expect(fixture.link.stops == 1)
        fixture.store.setEnabled(true, pluginID: fixture.manifest.id)
        #expect(fixture.link.discoveries == 1)
    }

    @Test @MainActor func upgradeKeepsTheIdentityAndRequiresNewBluetoothDeclaration() throws {
        let fixture = try Fixture(installLegacy: true)
        defer { fixture.cleanup() }
        #expect(fixture.store.installed.first?.manifest.version == "1.0.0")
        #expect(throws: PluginError.self) { try fixture.controller.discover() }
        #expect(fixture.link.discoveries == 0)
        let command = PluginCommand(action: .shareWirelessMicrophone)
        try fixture.store.saveCommand(command, pluginID: fixture.manifest.id)

        try fixture.store.installManifest(fixture.manifest)
        let upgraded = try #require(fixture.store.installed.first)
        #expect(upgraded.manifest.id == "com.untitled.wireless-microphone")
        #expect(upgraded.manifest.version == fixture.manifest.version)
        #expect(upgraded.commands.contains(command))
        #expect(upgraded.commands.filter { $0.action == .holdWirelessLocalMic }.count == 1)
        #expect(upgraded.manifest.permissions?.map(\.id) == [.bluetooth, .inputMonitoring, .accessibility, .microphone])
        #expect(upgraded.manifest.permissions?.dropFirst().allSatisfy(\.isOptional) == true)
        #expect(fixture.link.discoveries == 0)
        try fixture.connect()
        fixture.store.uninstall(fixture.manifest.id)
        #expect(fixture.store.installed.isEmpty && fixture.controller.connection == .idle)
    }

    @Test @MainActor func voiceOnlyInputOpensOnPressIgnoresOtherKeysAndCountsRealPCM() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.connect()
        let controls = f.controller.controls
        try controls.setVoiceKeyMonitoring(true)
        try controls.setVoiceShortcut(.functionTap)
        f.remoteInput.emit([.back])
        f.remoteInput.emit([])
        #expect(f.remoteKeys.actions.isEmpty && !controls.preferences.mappingEnabled)
        f.remoteInput.emit([.voice])
        #expect(f.link.writes.last == XiaomiRemoteVoice.open && f.controller.voiceStatus == .opening)
        f.link.emit(.control(Data([4, 0, 2, 17])))
        f.link.emit(.audio(Fixture.frame))
        f.remoteInput.emit([])
        #expect(f.link.writes.last == XiaomiRemoteVoice.close(stream: 17))
        try await wait { !f.output.isRunning }
        #expect(f.remoteKeys.pressed == [.functionTap, .functionTap])
        #expect(f.remoteKeys.released == [.functionTap, .functionTap])
        #expect(f.controller.voiceReport.packets == 1 && f.controller.voiceReport.samples == 240)
        let use = f.controller.journal.usage(days: 1)
        #expect(use.keys["voice"] == 1 && use.keys["back"] == nil && use.sessions == 1)
        #expect(f.controller.journal.history.isEmpty && f.controller.recordings.items.isEmpty)
    }

    @Test @MainActor func versionTwoPreferencesSurviveAndAutomaticProfilesFallBackToBase() throws {
        let old = Data(#"{"mappingEnabled":false,"voiceShortcut":"rightCommand","buttons":{"home":{"tap":{"action":"mute"},"doubleTap":{"action":"disabled"},"hold":{"action":"disabled"}}}}"#.utf8)
        var settings = try JSONDecoder().decode(XiaomiRemotePreferences.self, from: old)
        try settings.validate()
        var special = XiaomiButtonBindings()
        special.tap = .init(action: .playPause)
        let profile = XiaomiMappingProfile(name: "声音", applications: ["example.player"], buttons: ["home":special])
        settings.profiles = [profile]
        settings.selectedProfile = profile.id
        settings.automaticProfiles = true
        #expect(settings.activeProfile(application: "example.player") == profile.id)
        #expect(settings.mappings(for: .home, profile: settings.activeProfile(application: "another.app")).tap.action == .mute)
        #expect(settings.mappings(for: .home, profile: profile.id).tap.action == .playPause)
        #expect(settings.voiceShortcut == .rightCommand)
        let nested = XiaomiButtonBinding(action: .sequence, steps: [.init(action: .sequence)])
        #expect(throws: PluginError.self) { try nested.validate() }
    }

    @Test @MainActor func suspendedMacroCannotPostItsRemainingStepsAfterDisconnect() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.connect()
        try f.controller.controls.setMappingEnabled(true)
        let sequence = XiaomiButtonBinding(action: .sequence, steps: [.init(action: .mute), .init(action: .playPause)])
        try f.controller.controls.setBinding(sequence, button: .menu, gesture: .tap)
        f.remoteInput.emit([.menu])
        try await wait { f.remoteKeys.actions == [.mute] }
        f.controller.stop()
        try await Task.sleep(for: .milliseconds(160))
        #expect(f.remoteKeys.actions == [.mute])
    }

    @Test @MainActor func localRecordingRequiresOptInAndProducesACompleteWaveFile() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.connect()
        try f.controller.recordings.setEnabled(true)
        f.link.emit(.control(Fixture.hold))
        f.link.emit(.audio(Fixture.frame))
        f.link.emit(.control(Data([0])))
        let clip = try #require(f.controller.recordings.items.first)
        let bytes = try Data(contentsOf: clip.url)
        #expect(String(decoding: bytes.prefix(4), as: UTF8.self) == "RIFF")
        #expect(bytes.count == 524 && clip.seconds == 0.015)
        try f.controller.recordings.setEnabled(false)
        f.link.emit(.control(Fixture.hold))
        f.link.emit(.audio(Fixture.frame))
        f.link.emit(.control(Data([0])))
        #expect(f.controller.recordings.items.count == 1)
        try f.controller.recordings.delete(clip)
        #expect(f.controller.recordings.items.isEmpty)
    }

    @Test @MainActor func boundedReconnectWaitsForSamePairedDeviceAndStopsOnCancel() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.connect()
        try f.controller.controls.change { $0.reconnectAfterLoss = true }
        f.link.emit(.linkedDevice(f.device.id))
        f.link.emit(.failed("lost"))
        #expect(f.controller.connection == .discovering)
        let other = XiaomiVoiceRemote(id: UUID(), name: f.device.name)
        f.link.emit(.devices([other]))
        #expect(f.controller.connection == .discovering)
        f.link.emit(.devices([f.device]))
        #expect(f.controller.connection == .connecting(f.device.name))
        f.controller.stop()
        f.link.emit(.devices([f.device]))
        #expect(f.controller.connection == .idle)
    }

    @MainActor private func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    @MainActor private final class Fixture {
        nonisolated static let capabilities = Data([0x0B, 1, 0, 2, 3, 0, 120, 0, 0])
        nonisolated static let hold = Data([4, 3, 2, 1])
        nonisolated static let frame = Data(repeating: 0, count: 120)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let device = XiaomiVoiceRemote(id: UUID(), name: "Xiaomi Bluetooth Remote 2 Pro")
        let manifest: PluginManifest
        let link = TestLink()
        let output = TestAudio()
        let driver = TestPermissions()
        let store: PluginStore
        let controller: WirelessMicrophoneController
        let runtime: WirelessMicrophonePluginRuntime
        let remoteInput = TestRemoteInput()
        let remoteKeys = TestRemoteKeys()

        init(installLegacy: Bool = false) throws {
            let data = try Data(contentsOf: URL(fileURLWithPath: "Plugins/wireless-microphone/manifest.json"))
            manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            let link = self.link, output = self.output
            let input = remoteInput, keys = remoteKeys
            store = PluginStore(directory: directory, permissions: driver.center(), wirelessMicrophoneFactory: {
                WirelessMicrophoneController(link: link, output: output, controls: .init(input: input, output: keys))
            })
            if installLegacy {
                var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                old["version"] = "1.0.0"
                old["actions"] = ["shareWirelessMicrophone"]
                old["templates"] = []
                old["minimumHostVersion"] = "0.13.51"
                old["permissions"] = [["id": "system.microphone", "reason": "Legacy microphone"]]
                try store.installManifest(JSONDecoder().decode(PluginManifest.self, from: JSONSerialization.data(withJSONObject: old)))
            } else {
                try store.installManifest(manifest)
            }
            runtime = try #require(store.runtime.owner(of: .shareWirelessMicrophone) as? WirelessMicrophonePluginRuntime)
            controller = runtime.controller(for: manifest.id, in: store)
        }

        func toggle() throws { try runtime.toggle(pluginID: manifest.id, in: store) }

        func connect() throws {
            try toggle()
            link.emit(.devices([device]))
            try controller.connect(device.id)
            #expect(link.connectedID == device.id)
            link.emit(.subscribed)
            link.emit(.control(Self.capabilities))
        }

        func cleanup() {
            controller.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor private final class TestRemoteInput: XiaomiRemoteInput {
        var onButtons: ((Set<XiaomiRemoteButton>) -> Void)?
        var onState: ((XiaomiRemoteInputState) -> Void)?
        var starts = 0

        func start() { starts += 1; onState?(.active) }
        func stop() { onState?(.off) }
        func emit(_ buttons: Set<XiaomiRemoteButton>) { onButtons?(buttons) }
    }

    @MainActor private final class TestRemoteKeys: XiaomiRemoteKeyOutput {
        var actions: [XiaomiButtonAction] = []
        var pressed: [XiaomiVoiceShortcut] = []
        var released: [XiaomiVoiceShortcut] = []

        func perform(_ binding: XiaomiButtonBinding, for button: XiaomiRemoteButton) { actions.append(binding.action) }
        func pressVoiceShortcut(_ shortcut: XiaomiVoiceShortcut) -> Bool { pressed.append(shortcut); return true }
        func releaseVoiceShortcut(_ shortcut: XiaomiVoiceShortcut) { released.append(shortcut) }
    }

    @MainActor private final class TestPermissions {
        var state: HostPermissionStatus = .authorized
        func center() -> HostPermissionCenter {
            HostPermissionCenter(drivers: [
                .init(descriptor: .init(id: .bluetooth, title: "Bluetooth", summary: "", symbol: "link"),
                      status: { [self] in state }, request: {}, openSettings: {}),
                .init(descriptor: .init(id: .microphone, title: "Microphone", summary: "", symbol: "mic"),
                      status: { .authorized }, request: {}, openSettings: {}),
                .init(descriptor: .init(id: .inputMonitoring, title: "Input", summary: "", symbol: "keyboard"),
                      status: { .authorized }, request: {}, openSettings: {}),
                .init(descriptor: .init(id: .accessibility, title: "Accessibility", summary: "", symbol: "accessibility"),
                      status: { .authorized }, request: {}, openSettings: {}),
            ])
        }
    }

    @MainActor private final class TestLink: XiaomiRemoteLink {
        var onEvent: ((XiaomiRemoteLinkEvent) -> Void)?
        var discoveries = 0
        var stops = 0
        var connectedID: UUID?
        var systemPairingRemote: XiaomiVoiceRemote?
        var confirmations: [Bool] = []
        var writes: [Data] = []
        func discover() { discoveries += 1 }
        func stopDiscovery() {}
        func connect(_ id: UUID) throws { connectedID = id }
        func waitForSystemPairing(_ remote: XiaomiVoiceRemote) { systemPairingRemote = remote }
        func confirmPairingCode(_ confirmed: Bool) { confirmations.append(confirmed) }
        func send(_ data: Data) throws { writes.append(data) }
        func stop() {
            stops += 1
            systemPairingRemote = nil
        }
        func emit(_ event: XiaomiRemoteLinkEvent) { onEvent?(event) }
    }

    @MainActor private final class TestAudio: WirelessMicrophoneAudio {
        var inputName: String? = "Fixture Virtual Microphone"
        var isRunning = false
        var hasQueuedAudio = false
        var starts = 0
        var stops = 0
        var samples: [Int16] = []
        func start() throws { starts += 1; isRunning = true }
        func append(_ samples: [Int16]) throws { self.samples += samples; hasQueuedAudio = true }
        func stop() {
            if isRunning { stops += 1 }
            isRunning = false
            hasQueuedAudio = false
        }
    }
}
