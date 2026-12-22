import AppKit
import Carbon
import Combine
import Foundation
import Testing
import UntitledCore
@testable import UntitledCore
@testable import UntitledFeatureCapture
@testable import UntitledFeatureSharing
@testable import UntitledFeatureSpeech
@testable import UntitledComposition

@Suite(.serialized) struct DoubaoDictationTests {
    @Test func utf16SelectionAndFinalRevisionOwnOnlyTheDictationSpan() throws {
        let original = "前😀选中后"
        let selected = (original as NSString).range(of: "选中")
        var anchor = try DictationTextAnchor(value: original, selection: selected)
        let draft = try anchor.replacement("下午三点", value: original, selected: selected)
        #expect(draft == "前😀下午三点后")
        anchor.commit("下午三点")
        #expect(anchor.range == NSRange(location: selected.location, length: 4))
        let final = try anchor.replacement("下午 3 点。", value: draft, selected: anchor.expectedSelection)
        #expect(final == "前😀下午 3 点。后")
        #expect(throws: DictationTargetError.self) {
            try anchor.replacement("新文字", value: draft + "手改", selected: anchor.expectedSelection)
        }
        #expect(throws: DictationTargetError.self) {
            try anchor.replacement("新文字", value: draft, selected: NSRange(location: 0, length: 0))
        }
        #expect(throws: DictationTargetError.self) {
            try DictationTextAnchor(value: "小", selection: NSRange(location: 2, length: Int.max))
        }
    }

    @Test func hotkeyRepeatsAndReleasesAreBalanced() {
        var presses = HotKeyPressState()
        let transitions = [presses.transition(1, pressed: false), presses.transition(1, pressed: true),
                           presses.transition(1, pressed: true), presses.transition(1, pressed: false),
                           presses.transition(1, pressed: false), presses.transition(2, pressed: true),
                           presses.transition(3, pressed: true)]
        #expect(transitions == [false, true, false, true, false, true, true])
        let releases = presses.clear(), empty = presses.clear()
        let staleRelease = presses.transition(2, pressed: false)
        #expect(releases == [2, 3])
        #expect(empty.isEmpty)
        #expect(!staleRelease)
    }

    @Test @MainActor func nativeCarbonReleaseEventsAndRebindingBalanceHolds() throws {
        _ = NSApplication.shared
        let manager = HotKeyManager()
        defer { manager.clear() }
        var downs = 0, ups = 0
        try manager.register(HotKey(keyCode: UInt32(kVK_F20), modifiers: 0, key: "F20"),
                             onRelease: { ups += 1 }) { downs += 1 }
        func send(_ kind: UInt32) throws {
            var raw: EventRef?
            #expect(CreateEvent(nil, OSType(kEventClassKeyboard), kind, 0, 0, &raw) == noErr)
            let event = try #require(raw)
            defer { ReleaseEvent(event) }
            var identifier = EventHotKeyID(signature: 0x554E544C, id: 1)
            #expect(SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                      MemoryLayout<EventHotKeyID>.size, &identifier) == noErr)
            #expect(SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr)
        }
        try send(UInt32(kEventHotKeyPressed)); try send(UInt32(kEventHotKeyPressed))
        try send(UInt32(kEventHotKeyReleased)); try send(UInt32(kEventHotKeyReleased))
        #expect(downs == 1 && ups == 1)
        try send(UInt32(kEventHotKeyPressed))
        manager.clear()
        #expect(downs == 2 && ups == 2)
        try send(UInt32(kEventHotKeyReleased))
        #expect(ups == 2)
    }

    @Test @MainActor func globalSideButtonHoldAndSingleKeyToggleUseExistingCommandsWithoutPriorityMode() async throws {
        let dir = temporary(), deps = Dependencies()
        defer { try? FileManager.default.removeItem(at: dir) }
        @MainActor final class Inputs {
            var mouse: (@MainActor (CGEventType, CGEvent) -> Bool)?
            var keys: [String: @MainActor (Bool) -> Void] = [:]
            var keyboard: HotKeyManager.Driver { .init(register: { [self] key, callback in
                guard key.mouseButton == nil else { throw PluginError.invalid("mouse reached Carbon") }
                keys[key.identity] = callback
                return { [self] in keys.removeValue(forKey: key.identity) }
            }) }
            var pointer: PriorityHotKeyDriver { .init(start: { [self] handler in
                mouse = handler; return { [self] in mouse = nil }
            }, secureInput: { false }, keyIsDown: { _ in true }) }
            func side(_ type: CGEventType, flags: CGEventFlags = []) throws -> Bool {
                let event = try #require(CGEvent(source: nil)); event.type = type; event.flags = flags
                event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
                event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
                return mouse?(type, event) ?? false
            }
        }
        let inputs = Inputs()
        let speech = SpeechFeature(factory: { deps.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: dir,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: inputs.keyboard,
            sideButtonDriver: inputs.pointer
        )
        #expect(inputs.mouse == nil && !store.priorityHotKeysEnabled)
        var hold = try #require(store.commands(for: .speech).first { $0.action == .holdDoubaoDictation })
        var toggle = try #require(store.commands(for: .speech).first { $0.action == .toggleDoubaoDictation })
        hold.hotKey = .init(mouseButton: 3); let letter = HotKey(keyCode: 3, modifiers: 0, key: "F"); toggle.hotKey = letter
        try store.updateCommand(hold); try store.updateCommand(toggle)
        #expect(deps.sessions.isEmpty && store.hotKeyErrors.isEmpty)
        let controller = speech.controller(in: store)
        #expect(try inputs.side(.otherMouseDown)); #expect(try inputs.side(.otherMouseDown))
        try await wait { controller.phase == .listening }
        #expect(deps.sessions.count == 1 && deps.microphones[0].started == 1)
        #expect(try inputs.side(.otherMouseUp, flags: .maskShift))
        try await wait { controller.phase == .idle && controller.history.entries.count == 1 }
        let key = try #require(inputs.keys[letter.identity]); key(true); key(true); key(false)
        try await wait { controller.phase == .listening }
        key(true); key(false)
        try await wait { controller.phase == .idle && controller.history.entries.count == 2 }
        #expect(deps.sessions.count == 2)
        store.setHotKeysPaused(true); #expect(inputs.mouse == nil && inputs.keys.isEmpty)
        let reopened = AppStore(
            runtime: FeatureRuntimeRegistry([SpeechFeature()]),
            directory: dir,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: inputs.keyboard,
            sideButtonDriver: inputs.pointer
        )
        #expect(reopened.commands(for: .speech).contains(hold) && reopened.commands(for: .speech).contains(toggle))
        reopened.setEnabled(.speech, false); #expect(inputs.mouse == nil && inputs.keys.isEmpty)
    }

    @Test @MainActor func defaultRightCommandHoldsThenFinalizesWithoutStartingOnShortcuts() async throws {
        @MainActor final class Hardware {
            var held = false, otherInput = false
            var hook: (@MainActor (CGEventType, CGEvent) -> Bool)?
            var driver: PriorityHotKeyDriver { .init(start: { [self] h in hook = h; return { [self] in hook = nil } },
                secureInput: { false }, keyIsDown: { [self] in $0 == 54 && held }, chordSince: { [self] _ in otherInput }) }
            func edge(_ down: Bool) throws {
                held = down
                let e = try #require(CGEvent(source: nil)); e.type = .flagsChanged; e.flags = down ? [.maskCommand, .init(rawValue: 16)] : []
                e.setIntegerValueField(.keyboardEventKeycode, value: 54); e.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
                #expect(hook?(.flagsChanged,e) == false)
            }
        }
        let root = temporary(), h = Hardware(), d = Dependencies()
        defer { try? FileManager.default.removeItem(at: root) }
        let speech = SpeechFeature(factory: { d.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: root,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: .init(register: { key, _ in
                #expect(!key.isRightCommand); return {}
            }),
            modifierDriver: h.driver
        )
        let c = speech.controller(in: store)
        #expect(!store.priorityHotKeysEnabled && store.hotKeyErrors.isEmpty && d.microphones.isEmpty)
        try h.edge(true); try h.edge(false)
        h.otherInput = true; try h.edge(true); try await Task.sleep(for: .milliseconds(310)); try h.edge(false)
        #expect(c.phase == .idle && d.microphones.isEmpty)
        h.otherInput = false; try h.edge(true); try await wait { c.phase == .listening }; try h.edge(false)
        try await wait { c.phase == .idle && c.history.entries.count == 1 }
        #expect(d.sessions[0].finished == 1 && d.microphones[0].stopped > 0)
        try h.edge(true); try await wait { c.phase == .listening }; h.otherInput = true
        try await wait { c.phase == .idle }; try h.edge(false)
        #expect(d.sessions[1].finished == 0 && c.history.entries.count == 1)
        store.setHotKeysPaused(true); #expect(h.hook == nil)
        #expect(await store.prepareForQuit())
    }

    @Test @MainActor func liveGesturesRequireOnlyMicrophoneBeforeCapture() throws {
        let dependencies = Dependencies()
        let controller = dependencies.controller()
        var checks: [Set<HostPermissionID>] = []
        controller.isAllowed = { true }
        controller.requirePermissions = { checks.append($0); throw HostPermissionError.missing }
        #expect(throws: HostPermissionError.self) { try controller.toggle() }
        #expect(throws: HostPermissionError.self) { try controller.holdPressed(UUID()) }
        #expect(checks == [[.microphone], [.microphone]] && dependencies.targetCaptures == 0 && dependencies.copies.isEmpty)
        #expect(controller.phase == .idle && dependencies.microphones.isEmpty && dependencies.sessions.isEmpty)
    }

    @Test @MainActor func obsoleteInlineModesCannotOptUsersOutOfBubblePreviewOrResetPreferences() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("preferences.json")
        let old = Data(#"{"liveInput":false,"experimentalRealtimeInput":false,"usesDictationInputMethod":true,"maximumSeconds":60,"inputDeviceUID":"test.input"}"#.utf8)
        try old.write(to: url)
        let dependencies = Dependencies()
        let controller = dependencies.controller(preferencesURL: url)
        #expect(controller.preferences == DictationPreferences(maximumSeconds: 60, inputDeviceUID: "test.input"))
        var checks: [Set<HostPermissionID>] = []
        controller.isAllowed = { true }; controller.requirePermissions = { checks.append($0) }
        await controller.history.load()
        #expect(checks.isEmpty && dependencies.sessions.isEmpty && dependencies.microphones.isEmpty)
        #expect(try Data(contentsOf: url) == old)
        try controller.holdPressed(UUID())
        try await wait { controller.phase == .listening }
        #expect(checks.first == [.microphone] && dependencies.targetCaptures == 0)
        controller.stopRecording()
        try await wait { controller.phase == .idle }
        try await wait { controller.history.entries.count == 1 }
        #expect(dependencies.target.writes == [dependencies.sessions[0].finalText])
        #expect(try Data(contentsOf: url) == old)
    }

    @Test @MainActor func microphoneSelectionIsLazyAndPreservedOnCancel() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        var settings = controller.preferences; settings.inputDeviceUID = "test.microphone"
        try controller.savePreferences(settings)
        #expect(dependencies.microphones.isEmpty && dependencies.sessions.isEmpty)
        try controller.toggle()
        try await wait { controller.phase == .listening }
        #expect(dependencies.microphones[0].configuredUID == "test.microphone")
        controller.cancel()
        #expect(dependencies.microphones[0].stopped > 0 && controller.preferences.inputDeviceUID == "test.microphone")
        for invalid in ["", "\u{0}", String(repeating: "x", count: 1025)] {
            settings.inputDeviceUID = invalid
            #expect(throws: PluginError.self) { try settings.validate() }
        }
    }

    @Test @MainActor func emptyRecognitionKeepsCaptureDiagnosticsAfterStopping() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        dependencies.microphones[0].currentDiagnostics = .init(inputName: "Test input", callbacks: 4, capturedBytes: 1280, peakRMS: 0)
        dependencies.sessions[0].finalText = ""
        controller.stopRecording()
        try await wait { controller.phase == .idle }
        #expect(controller.audioDiagnostics?.capturedBytes == 1280)
        #expect(controller.notice.contains("静音音频"))
        #expect(controller.history.entries.isEmpty)
        #expect(dependencies.microphones[0].stopped > 0)
    }

    @Test @MainActor func missingFocusAndWhitespaceFinalNeverCopyThePriorDraft() async throws {
        let d = Dependencies(), c = d.allowedController()
        d.unsupported = true
        try c.toggle(); try await wait { c.phase == .listening }
        d.sessions[0].finalText = " \n\t"; d.sessions[0].onTranscript?("待校验")
        c.stopRecording(); try await wait { c.phase == .idle }
        #expect(d.targetCaptures == 0 && d.copies.isEmpty && c.notice.contains("草稿") && c.history.entries.isEmpty)
    }

    @Test @MainActor func secureFieldIsNeverWrittenAndMissingMicrophoneStillBlocksCapture() async throws {
        let d = Dependencies(), c = d.allowedController()
        c.requirePermissions = { _ in throw HostPermissionError.missing }
        #expect(throws: HostPermissionError.self) { try c.toggle() }
        #expect(d.sessions.isEmpty && d.microphones.isEmpty && d.copies.isEmpty)
        c.requirePermissions = { _ in }; d.secure = true
        try c.toggle(); try await wait { c.phase == .listening }
        #expect(d.targetCaptures == 0 && d.copies.isEmpty)
        c.stopRecording(); try await wait { c.phase == .idle }
        #expect(d.targetCaptures == 1 && d.target.finalCalls == 0 && d.copies == [d.sessions[0].finalText])
        #expect(c.notice.contains("密码框") && c.notice.contains("已复制"))
    }

    @Test @MainActor func togglePreviewsRevisionsThenInsertsOnlyFinalAndReleasesResources() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        let session = try #require(dependencies.sessions.first)
        session.onTranscript?("下午")
        session.onTranscript?("下午三点")
        #expect(controller.bubblePreview == "下午三点" && dependencies.target.writes.isEmpty)
        try controller.toggle()
        try await wait { controller.phase == .idle }
        #expect(dependencies.target.writes == ["下午 3 点。"] && controller.bubblePreview.isEmpty)
        #expect(controller.lastResult == "下午 3 点。")
        #expect(session.finished == 1 && session.cancelled > 0)
        #expect(dependencies.microphones[0].stopped > 0)
    }

    enum CompatibilityPasteCase: CaseIterable, Sendable {
        case hiddenFocus, disabled, switchedApp, switchedWindow, secure, denied, revoked, noEditableTarget
        case directWrite, directWriteFailed, timeLimit, cancelled
    }

    @Test(arguments: CompatibilityPasteCase.allCases) @MainActor
    func compatibilityPasteOnlyAfterExplicitStopWithNoExposedFocus(_ scenario: CompatibilityPasteCase) async throws {
        let d = Dependencies(), c = d.allowedController()
        d.focusNotExposed = ![.directWrite, .directWriteFailed, .noEditableTarget].contains(scenario)
        d.unsupported = scenario == .noEditableTarget
        d.secure = scenario == .secure
        d.insertionAccess = scenario != .denied
        d.target.changed = scenario == .directWriteFailed
        try c.savePreferences(.init(compatibilityPaste: scenario != .disabled))
        try c.toggle()
        try await wait { c.phase == .listening }
        d.sessions[0].finishDelay = .milliseconds(50)
        d.sessions[0].onTranscript?("草稿")
        #expect(d.pastes.isEmpty && d.copies.isEmpty && d.targetCaptures == 0)
        c.stopRecording(allowCompatibilityPaste: scenario != .timeLimit)
        if scenario == .switchedApp { d.foreground = 456 }
        if scenario == .switchedWindow { d.pasteWindow = 2 }
        if scenario == .revoked { d.insertionAccess = false }
        if scenario == .cancelled { c.cancel() }
        try await wait { c.phase == .idle }
        switch scenario {
        case .hiddenFocus:
            #expect(d.pastes.map { $0.0 } == ["下午 3 点。"] && d.pastes.map { $0.1 } == [123])
            #expect(d.copies.isEmpty && c.acknowledgedTextLength == 0 && c.notice.contains("已发送粘贴"))
        case .directWrite:
            #expect(d.target.writes == ["下午 3 点。"] && d.copies.isEmpty && d.pastes.isEmpty)
        case .cancelled: #expect(d.copies.isEmpty && d.pastes.isEmpty)
        default:
            #expect(d.pastes.isEmpty && d.copies == ["下午 3 点。"])
            if scenario == .directWriteFailed { #expect(d.target.finalCalls == 1) }
        }
    }

    @Test @MainActor func existingPreferencesDoNotOptIntoCompatibilityPaste() throws {
        let legacy = Data(#"{"maximumSeconds":30,"inputDeviceUID":"device"}"#.utf8)
        let baseline = try JSONDecoder().decode(DictationPreferences.self, from: legacy)
        #expect(baseline == .init(maximumSeconds: 30, inputDeviceUID: "device"))
        var enabled = baseline; enabled.compatibilityPaste = true
        #expect(try JSONDecoder().decode(DictationPreferences.self, from: JSONEncoder().encode(enabled)) == enabled)
    }

    @Test @MainActor func emptyFinalNeverErasesDraftOrClaimsSuccessfulPolishing() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        dependencies.sessions[0].finalText = ""
        dependencies.sessions[0].onTranscript?("中间草稿")
        #expect(controller.bubblePreview == "中间草稿" && dependencies.target.writes.isEmpty)
        controller.stopRecording()
        try await wait { controller.phase == .idle }
        #expect(controller.transcript == "中间草稿")
        #expect(dependencies.target.writes.isEmpty && dependencies.target.finalCalls == 0)
        #expect(controller.notice.contains("草稿"))
    }

    @Test @MainActor func wechatOverlappingStartStreamsAudioWhileConnecting() async throws {
        let dependencies = Dependencies()
        dependencies.acceptsEarlyAudio = true
        dependencies.startDelay = .milliseconds(200)
        let controller = dependencies.allowedController()
        defer { controller.cancel() }
        try controller.toggle()
        try await wait { dependencies.sessions.first?.started == 1 }
        let session = try #require(dependencies.sessions.first)
        try await wait { session.sentBeforeStartCompleted > 0 }
        #expect(session.startCompleted == 0 && controller.phase == .connecting)
        controller.stopRecording()
        #expect(controller.phase == .finishing)
        try await wait { controller.phase == .idle && controller.history.entries.count == 1 }
        #expect(session.startCompleted == 1 && session.finished == 1)
        #expect(dependencies.target.writes == [session.finalText])
        #expect(dependencies.microphones[0].stopped >= 1)
    }

    @Test @MainActor func wechatCancelWhileConnectingStopsEarlyAudioWithoutLateFinal() async throws {
        let dependencies = Dependencies()
        dependencies.acceptsEarlyAudio = true
        dependencies.suspendStart = true
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { dependencies.sessions.first?.started == 1 }
        try await wait { (dependencies.sessions.first?.sentBeforeStartCompleted ?? 0) > 0 }
        controller.cancel()
        try await wait { controller.phase == .idle }
        #expect(dependencies.target.writes.isEmpty && dependencies.copies.isEmpty)
        #expect(controller.history.entries.isEmpty && dependencies.sessions.first?.finished == 0)
        #expect(dependencies.sessions.first?.cancelled == 1)
        #expect(dependencies.microphones[0].stopped == 1)
    }

    @Test @MainActor func wechatStartFailureSurfacesAfterEarlyAudioWithoutSubmitting() async throws {
        let dependencies = Dependencies()
        dependencies.acceptsEarlyAudio = true
        dependencies.startDelay = .milliseconds(120)
        dependencies.startFailure = PluginError.network("模拟连接失败")
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { dependencies.sessions.first?.started == 1 }
        try await wait { (dependencies.sessions.first?.sentBeforeStartCompleted ?? 0) > 0 }
        try await wait { controller.phase == .idle }
        #expect(controller.notice.contains("模拟连接失败"))
        #expect(dependencies.target.writes.isEmpty && dependencies.copies.isEmpty)
        #expect(controller.history.entries.isEmpty && dependencies.sessions.first?.finished == 0)
        #expect(dependencies.microphones[0].stopped == 1)
    }

    @Test @MainActor func holdReleaseDuringConnectingFinishesTheCapturedShortUtterance() async throws {
        let dependencies = Dependencies()
        dependencies.startDelay = .milliseconds(150)
        let controller = dependencies.allowedController()
        let command = UUID()
        try controller.holdPressed(command)
        #expect(dependencies.microphones.first?.started == 1)
        try await wait { dependencies.sessions.first?.started == 1 }
        controller.holdReleased(command)
        #expect(controller.phase == .finishing)
        #expect(dependencies.microphones.first?.stopped == 1)
        try await wait { controller.phase == .idle }
        #expect(dependencies.microphones.first?.started == 1)
        #expect(dependencies.sessions.first?.finished == 1)
        #expect(dependencies.sessions.first?.sentBytes == 640)
    }

    @Test @MainActor func cancelWhileConnectingNeverRestartsAudioOrWritesALateFinal() async throws {
        let dependencies = Dependencies()
        dependencies.suspendStart = true
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { dependencies.sessions.first?.started == 1 }
        controller.cancel()
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.phase == .idle)
        #expect(dependencies.microphones.first?.started == 1)
        #expect(dependencies.microphones.first?.stopped == 1)
        #expect(dependencies.sessions.first?.finished == 0)
        #expect(dependencies.sessions.first?.cancelled == 1)
        #expect(dependencies.target.writes.isEmpty)
    }

    enum EscapeStage: CaseIterable, Sendable { case connecting, listening, waitingForFinal, hold }

    @Test(arguments: EscapeStage.allCases) @MainActor
    func escapeCancelsOnlyTheActiveUtterance(_ stage: EscapeStage) async throws {
        let folder = temporary(), d = Dependencies(), keys = EscapeKeys()
        defer { try? FileManager.default.removeItem(at: folder) }
        let speech = SpeechFeature(factory: { d.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: folder,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: keys.driver
        )
        let c = speech.controller(in: store)
        defer { c.cancel() }
        #expect(keys.handlers[EscapeKeys.bare] == nil && keys.handlers[EscapeKeys.withCommand] == nil)
        let hold = try #require(store.commands(for: .speech).first { $0.action == .holdDoubaoDictation })
        d.suspendStart = stage == .connecting
        if stage == .hold { try speech.perform(.holdDoubaoDictation, holdCommandID: hold.id, in: store) }
        else { try speech.perform(.toggleDoubaoDictation, in: store) }
        try await wait { stage == .connecting ? d.sessions.first?.started == 1 : c.phase == .listening }
        let session = try #require(d.sessions.first)
        let lateDraft = session.onTranscript
        if stage != .connecting { session.onTranscript?("这段不提交") }
        if stage == .waitingForFinal {
            session.finishDelay = .seconds(1)
            c.stopRecording()
            try await wait { session.finished == 1 }
        }
        let callback = try #require(keys.handlers[stage == .hold ? EscapeKeys.withCommand : EscapeKeys.bare])
        let finishedBeforeCancel = session.finished
        callback(true)
        c.holdReleased(hold.id)
        lateDraft?("过期的识别回调")
        #expect(c.phase == .idle && c.notice.contains("取消") && c.bubblePreview.isEmpty)
        #expect(keys.handlers[EscapeKeys.bare] == nil && keys.handlers[EscapeKeys.withCommand] == nil)
        #expect(session.cancelled == 1 && session.finished == finishedBeforeCancel && d.microphones[0].stopped > 0)

        d.suspendStart = false
        try c.toggle()
        try await wait { c.phase == .listening }
        callback(false); callback(true) // A callback queued by the previous registration.
        #expect(c.phase == .listening)
        #expect(d.targetCaptures == 0 && d.target.writes.isEmpty && d.copies.isEmpty && c.history.entries.isEmpty)
        c.cancel()
        #expect(keys.handlers[EscapeKeys.bare] == nil)
    }

    @Test @MainActor func escapeTracksShortcutPauseAndReleasesOnDisable() async throws {
        let folder = temporary(), d = Dependencies(), keys = EscapeKeys()
        defer { try? FileManager.default.removeItem(at: folder) }
        let speech = SpeechFeature(factory: { d.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: folder,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: keys.driver
        )
        let c = speech.controller(in: store)
        defer { c.cancel(); HotKeyRecordingSession.setRecording(false) }
        try c.toggle()
        try await wait { c.phase == .listening }
        #expect(keys.handlers[EscapeKeys.bare] != nil)
        store.setHotKeysPaused(true)
        #expect(keys.handlers[EscapeKeys.bare] == nil && c.phase == .listening)
        store.setHotKeysPaused(false)
        #expect(keys.handlers[EscapeKeys.bare] != nil)
        HotKeyRecordingSession.setRecording(true)
        try await wait { keys.handlers[EscapeKeys.bare] == nil }
        #expect(c.phase == .listening)
        HotKeyRecordingSession.setRecording(false)
        try await wait { keys.handlers[EscapeKeys.bare] != nil }
        store.setEnabled(.speech, false)
        #expect(keys.handlers[EscapeKeys.bare] == nil && c.phase == .idle)
    }

    @Test @MainActor func occupiedEscapeLeavesExistingShortcutsAndDeliveryIntact() async throws {
        let folder = temporary(), d = Dependencies(), keys = EscapeKeys()
        defer { try? FileManager.default.removeItem(at: folder) }
        keys.occupied = [EscapeKeys.bare]
        let speech = SpeechFeature(factory: { d.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: folder,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: keys.driver
        )
        let commands = store.commands(for: .speech)
        let c = speech.controller(in: store)
        defer { c.cancel() }
        try c.toggle()
        try await wait { c.phase == .listening }
        #expect(keys.handlers[EscapeKeys.bare] == nil && store.commands(for: .speech) == commands)
        try speech.perform(.cancelDoubaoDictation, in: store)
        #expect(c.phase == .idle && d.targetCaptures == 0 && d.copies.isEmpty)

        keys.occupied.removeAll()
        d.target.blockFinal = true
        try c.toggle()
        try await wait { c.phase == .listening }
        let old = try #require(keys.handlers[EscapeKeys.bare])
        c.stopRecording()
        try await wait { d.target.blockedFinal != nil }
        #expect(keys.handlers[EscapeKeys.bare] == nil)
        old(true)
        #expect(c.phase == .finishing && !c.notice.contains("取消"))
        let finished = try #require(d.target.blockedFinal)
        d.target.blockedFinal = nil; finished.resume()
        try await wait { c.phase == .idle }
        #expect(d.target.writes == [d.sessions[1].finalText] && keys.handlers[EscapeKeys.bare] == nil)
    }

    @Test @MainActor func holdOwnsItsSessionAndDoesNotStopAnExistingToggle() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        let command = UUID()
        try controller.holdPressed(command)
        try await wait { controller.phase == .listening }
        controller.holdReleased(UUID())
        #expect(controller.phase == .listening)
        controller.holdReleased(command)
        try await wait { controller.phase == .idle }
        try controller.toggle()
        try await wait { controller.phase == .listening }
        try controller.holdPressed(command)
        controller.holdReleased(command)
        #expect(controller.phase == .listening)
        #expect(dependencies.sessions.count == 2)
        controller.cancel()
    }

    @Test(arguments: [false, true]) @MainActor func noFieldSupportsBothGesturesAndCopiesOnlyTheFinal(hold: Bool) async throws {
        let d = Dependencies(), c = d.allowedController(), key = UUID()
        d.unsupported = true
        if hold { try c.holdPressed(key) } else { try c.toggle() }
        try await wait { c.phase == .listening }
        let s = d.sessions[0]; s.onTranscript?("草稿"); s.finishUpdates = ["收尾草稿"]
        #expect(d.targetCaptures == 0 && d.copies.isEmpty && d.microphones[0].started == 1)
        var observedClosingDraft = false
        let observation = c.$captionSlice.sink { caption in
            if caption.summary == "收尾草稿" {
                observedClosingDraft = true
                #expect(d.targetCaptures == 0 && d.copies.isEmpty)
            }
        }
        defer { observation.cancel() }
        if hold { c.holdReleased(key) } else { try c.toggle() }
        c.stopRecording()
        try await wait { c.phase == .idle && c.history.entries.count == 1 }
        #expect(observedClosingDraft)
        #expect(s.finished == 1 && d.targetCaptures == 1 && d.target.finalCalls == 0 && d.copies == [s.finalText])
    }

    @Test @MainActor func deliveryRaceCopiesOnceAndOldCallbacksCannotReachANewSession() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        let stale = dependencies.sessions[0].onTranscript
        dependencies.target.changed = true
        dependencies.sessions[0].onTranscript?("不应强行输入")
        #expect(controller.phase == .listening && dependencies.targetCaptures == 0)
        controller.stopRecording()
        try await wait { controller.phase == .idle }
        #expect(dependencies.target.writes.isEmpty)
        #expect(controller.notice.contains("改变") && dependencies.copies == [dependencies.sessions[0].finalText])
        try await wait { controller.history.entries.count == 1 }
        #expect(controller.history.entries[0].preview == dependencies.sessions[0].finalText)
        dependencies.target.changed = false
        try controller.toggle()
        try await wait { controller.phase == .listening }
        stale?("过期回调")
        #expect(controller.transcript.isEmpty)
        #expect(dependencies.target.writes.isEmpty)
        controller.cancel()
    }

    @Test @MainActor func foregroundChangesDoNotPollOrInterruptCaptureAndAccessCanBeRevokedAtFinal() async throws {
        let d = Dependencies(), c = d.allowedController()
        defer { c.cancel() }
        d.unsupported = true
        try c.toggle(); try await wait { c.phase == .listening }
        d.sessions[0].onTranscript?("桌面"); d.unsupported = false; d.secure = true
        try await wait { c.seconds >= 1 }
        d.secure = false; d.insertionAccess = false
        #expect(c.phase == .listening && d.targetCaptures == 0 && d.insertionChecks == 0)
        c.stopRecording(); try await wait { c.phase == .idle }
        #expect(d.targetCaptures == 0 && d.target.finalCalls == 0 && d.insertionChecks == 1)
        #expect(d.copies == [d.sessions[0].finalText] && c.notice.contains("辅助功能"))
    }

    @Test @MainActor func finishingRevisionsAreObservedButOnlyTheFinalIsCommitted() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        let session = dependencies.sessions[0]
        session.onTranscript?("明天下午三点")
        #expect(controller.bubblePreview == "明天下午三点" && dependencies.target.writes.isEmpty)
        session.finishUpdates = ["明天下午三点，", "明天下午 3 点，开会"]
        session.finalText = "明天下午 3 点，开会。"
        controller.stopRecording()
        try await wait { controller.phase == .idle }
        #expect(dependencies.target.writes == [session.finalText])
        #expect(dependencies.target.finalCalls == 1)
        try await wait { !controller.history.entries.isEmpty }
        #expect(controller.history.entries.map(\.preview) == [session.finalText])
    }

    @Test @MainActor func finishingStillPreviewsRevisionsButRepeatedStopDoesNotSubmitTwice() async throws {
        let d = Dependencies(), c = d.allowedController()
        try c.toggle(); try await wait { c.phase == .listening }
        let s = d.sessions[0]
        s.onTranscript?("初稿"); s.finishUpdates = ["收尾修订"]; s.finishDelay = .milliseconds(180)
        c.stopRecording(); c.stopRecording(); try c.toggle(); c.holdReleased(UUID())
        try await wait { c.bubblePreview == "收尾修订" }
        #expect(c.phase == .finishing && d.target.writes.isEmpty && c.acknowledgedTextLength == 0)
        try await wait { c.phase == .idle }
        #expect(d.target.writes == [s.finalText] && s.finished == 1 && d.target.finalCalls == 1)
    }

    @Test @MainActor func identicalBubbleTextAndFinalStillRequiresExactlyOneInsertion() async throws {
        let d = Dependencies(), c = d.allowedController()
        try c.toggle(); try await wait { c.phase == .listening }
        let s = d.sessions[0]; s.onTranscript?(s.finalText)
        #expect(c.bubblePreview == s.finalText && d.target.writes.isEmpty)
        c.stopRecording(); try await wait { c.phase == .idle }
        #expect(d.target.writes == [s.finalText] && d.target.finalCalls == 1)
    }

    @Test @MainActor func stalledFinalDeliveryReleasesSessionAndKeepsExactlyOneFinal() async throws {
        let deps = Dependencies(); deps.deliveryBudget = .milliseconds(80)
        let controller = deps.allowedController()
        try controller.toggle(); try await wait { controller.phase == .listening }
        let session = deps.sessions[0]; session.onTranscript?("仅预览草稿")
        #expect(controller.bubblePreview == "仅预览草稿" && deps.target.writes.isEmpty)
        deps.target.blockFinal = true; session.finalText = "这是定稿，有标点。"
        controller.stopRecording()
        try await wait { deps.target.blockedFinal != nil }
        #expect(controller.statusTitle == "正在更新输入框")
        try await wait { controller.phase == .idle && controller.history.entries.count == 1 }
        #expect(controller.notice.contains("粘贴前请核对") && deps.copies == [session.finalText] && controller.history.entries[0].preview == session.finalText)
        #expect(deps.microphones[0].stopped > 0 && session.cancelled > 0 && deps.target.finalCalls == 1)
        try controller.toggle(); try await wait { controller.phase == .listening }
        deps.target.blockedFinal?.resume(); deps.target.blockedFinal = nil
        try await Task.sleep(for: .milliseconds(25))
        #expect(controller.phase == .listening && deps.target.writes.isEmpty && deps.copies == [session.finalText] && controller.notice.isEmpty)
        controller.cancel()
    }

    @Test @MainActor func aServiceFinalWithoutPunctuationIsDeliveredWithoutInventingAPeriod() async throws {
        let deps = Dependencies(), controller = deps.allowedController()
        try controller.toggle(); try await wait { controller.phase == .listening }
        let session = deps.sessions[0]; session.finalText = "一个标题"
        session.onTranscript?("一个标"); controller.stopRecording()
        try await wait { controller.phase == .idle && controller.history.entries.count == 1 }
        #expect(controller.notice.isEmpty && controller.history.entries[0].preview == session.finalText)
        #expect(deps.target.writes.last == "一个标题" && deps.target.finalCalls == 1)
    }

    @Test @MainActor func finalizationSurvivesSlowResponsesWhileProgressContinues() async throws {
        let deps = Dependencies(); deps.recognitionBudget = .milliseconds(500)
        let controller = deps.allowedController()
        try controller.toggle(); try await wait { controller.phase == .listening }
        let session = deps.sessions[0]
        session.finishUpdates = ["开始定稿", "收到新一段", "还在修订", "最后一段"]
        session.finishUpdateInterval = .milliseconds(225)
        session.finishDelay = .milliseconds(375)
        controller.stopRecording()
        try await wait { controller.bubblePreview == "最后一段" }
        #expect(controller.phase == .finishing && deps.target.writes.isEmpty)
        try await Task.sleep(for: .milliseconds(275))
        session.onRecognitionProgress?()
        try await wait { controller.phase == .idle && controller.history.entries.count == 1 }
        #expect(deps.target.writes == [session.finalText] && deps.target.finalCalls == 1)
        #expect(controller.recoverableDraft.isEmpty)
    }

    @Test @MainActor func recognitionDeadlineNeverPromotesAnUnpunctuatedDraft() async throws {
        let deps = Dependencies(); deps.recognitionBudget = .milliseconds(100)
        let controller = deps.allowedController()
        try controller.toggle(); try await wait { controller.phase == .listening }
        let session = deps.sessions[0]
        session.onTranscript?("尚未定稿")
        session.finishUpdates = Array(repeating: "尚未定稿", count: 8)
        session.finishUpdateInterval = .milliseconds(60)
        session.finishDelay = .seconds(5)
        controller.stopRecording()
        try await wait { controller.phase == .idle }
        #expect(controller.recognitionUpdates < 1 + session.finishUpdates.count)
        #expect(controller.recoverableDraft == "尚未定稿")
        #expect(controller.resultText == "尚未定稿" && controller.history.entries.isEmpty && deps.target.finalCalls == 0)
        #expect(controller.notice.contains("超时") && session.cancelled > 0 && deps.microphones[0].stopped > 0 && deps.copies.isEmpty && deps.targetCaptures == 0)
    }

    @Test @MainActor func cancelDuringFinalAcknowledgementNeverReplaysIt() async throws {
        let dependencies = Dependencies()
        dependencies.target.delay = .seconds(5)
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        controller.stopRecording()
        try await wait { dependencies.target.finalCalls == 1 }
        controller.cancel()
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.phase == .idle && dependencies.target.writes.isEmpty)
        #expect(dependencies.target.finalCalls == 1 && dependencies.copies.isEmpty)
        #expect(controller.history.entries.isEmpty)
        #expect(controller.resultText == dependencies.sessions[0].finalText && controller.notice.contains("定稿仍可"))
    }

    @Test @MainActor func burstOfPartialsChangesOnlyTheBubbleAndNeverTruncatesDelivery() async throws {
        let dependencies = Dependencies()
        dependencies.target.delay = .milliseconds(100)
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        let session = dependencies.sessions[0]
        let sentence = "计划是明天下午开会，然后核对预算。"
        for i in 1...200 { session.onTranscript?(sentence + String(i)) }
        let long = String(repeating: sentence, count: 100) + "最后一句👨‍👩‍👧‍👦"
        session.onTranscript?(long)
        #expect(controller.bubblePreview == "…" + String(long.suffix(96)))
        #expect(controller.resultText == long && dependencies.target.finalCalls == 0)
        session.finalText = long + "。"
        controller.stopRecording(); try await wait { controller.phase == .idle }
        #expect(dependencies.target.writes == [session.finalText])
        #expect(controller.transcript == session.finalText && controller.bubblePreview.isEmpty)
        #expect(controller.acknowledgedTextLength == session.finalText.utf16.count)
    }

    @Test @MainActor func cancellingTheBubbleNeverSubmitsAPartialOrLateFinal() async throws {
        let d = Dependencies(), c = d.allowedController()
        try c.toggle(); try await wait { c.phase == .listening }
        let s = d.sessions[0], late = s.onTranscript
        s.onTranscript?("不要迟到写入"); s.finishDelay = .milliseconds(180)
        c.stopRecording(); try await wait { s.finished == 1 }
        c.cancel(); late?("过期"); try await Task.sleep(for: .milliseconds(230))
        #expect(c.phase == .idle && c.resultText == "不要迟到写入" && c.bubblePreview.isEmpty)
        #expect(d.target.writes.isEmpty && d.target.finalCalls == 0 && d.targetCaptures == 0 && d.copies.isEmpty && c.history.entries.isEmpty)
    }

    @Test @MainActor func networkFailureKeepsRecoverableDraftWithoutSubmitting() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        dependencies.sessions[0].onTranscript?("网络断开前已经识别的半句")
        dependencies.sessions[0].onFailure?(PluginError.network("模拟断网"))
        #expect(controller.phase == .idle)
        #expect(dependencies.microphones[0].stopped > 0)
        #expect(controller.recoverableDraft == "网络断开前已经识别的半句")
        #expect(controller.notice.contains("连接中断/网络失败") && controller.notice.contains("已保留未定稿草稿"))
        #expect(controller.notice.contains("模拟断网") && controller.history.entries.isEmpty)
        #expect(dependencies.target.writes.isEmpty && dependencies.target.finalCalls == 0 && dependencies.copies.isEmpty)

        // The draft survives until a new dictation gesture explicitly replaces it.
        try controller.toggle()
        #expect(controller.recoverableDraft.isEmpty)
        try await wait { controller.phase == .listening }
        controller.requirePermissions = { _ in throw HostPermissionError.missing }
        try await wait { controller.phase == .idle }
        #expect(dependencies.microphones[1].stopped > 0)
        #expect(dependencies.sessions[1].cancelled > 0)
        #expect(controller.recoverableDraft.isEmpty)
    }

    @Test @MainActor func weChatNetworkErrorTextKeepsRecoverableDraft() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        dependencies.sessions[0].onTranscript?("微信断网前已转写")
        dependencies.sessions[0].onFailure?(WeChatASRStandbyPool.serviceError)
        #expect(controller.recoverableDraft == "微信断网前已转写")
        #expect(controller.notice.contains("请检查网络") && controller.notice.contains("已保留未定稿草稿"))
        #expect(dependencies.target.writes.isEmpty && dependencies.copies.isEmpty && controller.history.entries.isEmpty)
    }

    @Test @MainActor func userCancellationAndPermissionFailureNeverRetainPartialDraft() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        try controller.toggle()
        try await wait { controller.phase == .listening }
        dependencies.sessions[0].onTranscript?("用户主动取消前的半句")
        controller.cancel()
        #expect(controller.phase == .idle && controller.recoverableDraft.isEmpty)
        #expect(controller.notice == "听写已取消。")
        #expect(dependencies.target.writes.isEmpty && dependencies.copies.isEmpty && controller.history.entries.isEmpty)

        try controller.toggle()
        try await wait { controller.phase == .listening }
        dependencies.sessions[1].onTranscript?("权限失效前的半句")
        controller.requirePermissions = { _ in throw HostPermissionError.missing }
        try await wait { controller.phase == .idle }
        #expect(controller.recoverableDraft.isEmpty)
        #expect(controller.notice == "权限已失效，听写已停止。")
        #expect(dependencies.target.writes.isEmpty && dependencies.copies.isEmpty && controller.history.entries.isEmpty)
    }

    @Test @MainActor func panelActionWorksWithoutAccessibilityAndNeverPresentsPermissionManagement() async throws {
        let d = Dependencies(), root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let center = HostPermissionCenter(drivers: [HostPermissionID.microphone, .accessibility].map { id in
            .init(descriptor: .init(id: id, title: id.rawValue, summary: "测试", symbol: "checkmark"),
                  status: { id == .microphone ? .authorized : .notGranted }, request: { Issue.record("Unexpected prompt") }, openSettings: {})
        })
        var presentations = 0; center.presentManagement = { presentations += 1 }
        let speech = SpeechFeature(factory: { d.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: root,
            permissions: center,
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )
        let c = speech.controller(in: store)
        #expect(d.sessions.isEmpty && d.targetCaptures == 0 && d.copies.isEmpty)
        try speech.perform(.toggleDoubaoDictation, in: store)
        try await wait { c.phase == .listening }; d.sessions[0].onTranscript?("面板开始")
        try speech.perform(.toggleDoubaoDictation, in: store)
        try await wait { c.phase == .idle }
        #expect(d.targetCaptures == 0 && d.copies == [d.sessions[0].finalText] && c.notice.contains("已复制"))
        #expect(center.pendingRequest == nil && presentations == 0)
    }

    @Test @MainActor func featureLifecycleIsLazyAndKeepsUserBindingsAcrossDisableAndQuit() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let dependencies = Dependencies()
        let center = permissionCenter()
        let speech = SpeechFeature(factory: { dependencies.controller(preferencesURL: $0) })
        let store = AppStore(
            runtime: FeatureRuntimeRegistry([speech]),
            directory: root,
            permissions: center,
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )
        #expect(dependencies.sessions.isEmpty)
        #expect(store.commands(for: .speech).count == 2)
        let controller = speech.controller(in: store)
        var settings = controller.preferences
        settings.maximumSeconds = 60
        try controller.savePreferences(settings)
        await controller.history.record(id: UUID(), text: "历史记录")
        let command = try #require(store.commands(for: .speech).first)
        try speech.perform(.toggleDoubaoDictation, in: store)
        try await wait { controller.phase == .listening }
        store.setEnabled(.speech, false)
        #expect(controller.phase == .idle)
        #expect(dependencies.sessions[0].cancelled > 0)
        #expect(dependencies.microphones[0].stopped > 0)
        store.setEnabled(.speech, true)
        var edited = command; edited.hotKey = nil
        try store.updateCommand(edited)
        #expect(store.commands(for: .speech).first(where: { $0.id == edited.id })?.hotKey == nil)
        #expect(speech.controller(in: store).preferences.maximumSeconds == 60)
        #expect(controller.history.entries.map(\.preview) == ["历史记录"])
        try speech.perform(.toggleDoubaoDictation, in: store)
        try await wait { controller.phase == .listening }
        #expect(await store.prepareForQuit())
        #expect(controller.phase == .idle)
        #expect(throws: PluginError.self) { try speech.perform(.toggleDoubaoDictation, in: store) }
    }

    @Test @MainActor func tenCancelCyclesReleaseEachSessionAndMicrophone() async throws {
        let dependencies = Dependencies()
        let controller = dependencies.allowedController()
        for _ in 0..<10 {
            try controller.toggle()
            try await wait { controller.phase == .listening }
            controller.cancel()
            #expect(controller.phase == .idle)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(dependencies.sessions.count == 10)
        #expect(dependencies.sessions.allSatisfy { $0.cancelled == 1 && $0.onTranscript == nil && $0.onFailure == nil })
        #expect(dependencies.microphones.allSatisfy { $0.started == 1 && $0.stopped > 0 })
    }

    @Test @MainActor func bubbleCrossfadesToOneLineAndWidensWithoutTakingKeyboardFocus() async throws {
        _ = NSApplication.shared
        let d = Dependencies(), c = d.allowedController()
        try c.toggle(); defer { c.cancel() }
        try await wait { c.phase == .listening }
        let hud = DictationHUD(), key = NSApp.keyWindow
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let testProcess = ProcessInfo.processInfo.processIdentifier
        hud.show(controller: c); defer { hud.close() }
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
        let window = try #require(NSApp.windows.first { $0.identifier?.rawValue == "doubao.dictation.hud" })
        #expect(!window.canBecomeKey && !window.canBecomeMain && window.styleMask.contains(.nonactivatingPanel))
        #expect(window.ignoresMouseEvents)
        let canvas = window.frame, session = d.sessions[0]
        if let screen = window.screen { #expect(abs(canvas.midX - screen.visibleFrame.midX) <= 1) }
        let stage = try #require(window.contentView as? DictationHUDStage)
        let content = try #require(stage.plate), compact = content.frame
        #expect(compact.size == DictationHUDStyle.defaults.compact && compact.minY == 0)
        #expect(compact.midX == stage.bounds.midX)
        if #available(macOS 26, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let glass = try #require(content as? NSGlassEffectView)
            #expect(glass.style == .regular && glass.contentView != nil)
        }
        func first<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let typed = view as? T { return typed }
            for child in view.subviews { if let match = first(type, in: child) { return match } }
            return nil
        }
        try await wait { first(DictationWaveView.self, in: content) != nil }
        let compactWave = try #require(first(DictationWaveView.self, in: content))
        let waveRect = compactWave.convert(compactWave.bounds, to: content)
        #expect(abs(waveRect.width - DictationWaveMotion.compactWidth) <= 1 && waveRect.height == DictationWaveMotion.slotHeight)
        #expect(abs(waveRect.midX - content.bounds.midX) <= 1 && abs(waveRect.midY - content.bounds.midY) <= 1 && waveRect.minY >= 4)
        func render(_ variant: String) async throws {
            guard let path = ProcessInfo.processInfo.environment["UNTITLED_DICTATION_HUD_PREVIEW"] else { return }
            try await Task.sleep(for: .milliseconds(700))
            content.layoutSubtreeIfNeeded()
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let url = URL(fileURLWithPath: path)
            let out = variant.isEmpty ? url : url.deletingPathExtension().appendingPathExtension(variant + ".png")
            try bitmap.representation(using: .png, properties: [:])?.write(to: out)
        }
        try await render("compact")
        session.onTranscript?("明天下午三点")
        try await wait { stage.openness == 1 && stage.wave == nil }
        let expanded = content.frame
        #expect(window.frame == canvas && expanded.height == DictationHUDStyle.defaults.expanded.height)
        #expect(expanded.width > compact.width && expanded.width < canvas.width)
        #expect(abs(expanded.midX - compact.midX) <= 1 && expanded.minY == compact.minY)
        #expect(first(DictationWaveView.self, in: content) == nil && compactWave.window == nil && !compactWave.isAnimating)
        let ink = try #require(first(DictationCaptionView.self, in: content))
        let inkFrame = ink.convert(ink.bounds, to: content)
        #expect(abs(inkFrame.width - DictationHUDStyle.defaults.captionWidth(in: content.bounds.width)) <= 1)
        #expect(abs(inkFrame.midY - content.bounds.midY) <= 1 && inkFrame.height == DictationHUDStyle.captionHeight)
        #expect(content.bounds.contains(inkFrame))
        let large = String(repeating: "这是一句话，然后是另一句话。", count: 32) + "注意：最后一行是最新的草稿。"
        session.onTranscript?(large)
        try await wait { abs(content.frame.width - canvas.width) < 0.01 }
        #expect(window.frame == canvas && content.frame.height == expanded.height && content.frame.midX == expanded.midX)
        #expect(c.bubblePreview.hasSuffix("最后一行是最新的草稿。") && stage.wave == nil)
        #expect(d.target.writes.isEmpty && NSApp.keyWindow === key)
        // The user's frontmost app can change while awaiting AppKit. What must
        // not happen is activation of our process by the nonactivating panel.
        if front != testProcess { #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier != testProcess) }
        if ProcessInfo.processInfo.environment["UNTITLED_DICTATION_HUD_PREVIEW"] != nil {
            window.appearance = NSAppearance(named: .aqua); try await render("")
            window.appearance = NSAppearance(named: .darkAqua); try await render("dark")
            session.onTranscript?("明天下午 3 点，一起喝杯咖啡。"); try await render("short")
        }
        hud.close()
        #expect(!window.isVisible && !stage.isAnimating)
    }

    @Test(arguments: [false, true]) @MainActor func syntheticPCMAnimatesActualPixelsEvenWhileASRIsBlocked(connecting: Bool) async throws {
        // No device, document, system pasteboard, network or visible test window.
        @MainActor final class Source: DictationAudioSource {
            let box = DictationAudioMailbox()
            var diagnostics: DictationAudioDiagnostics? { box.diagnostics() }
            var meterReadings: AsyncStream<DictationMeterReading>? { box.meterReadings }
            func start() throws {}
            func stop() { box.beginStopping() }
            func setStreaming() { box.setStreaming() }
            func validateBuffer() throws { try box.validate() }
            func read() throws -> (pcm: Data, level: Float) { try box.drain() }
        }
        let mic = Source(), session = Session()
        session.suspendStart = connecting; session.sendDelay = .seconds(15)
        let c = DoubaoDictationController(showsHUD: false, makeSession: { _ in session }, makeMicrophone: { mic },
                        makeTarget: { throw DictationTargetError.unavailable }, copyFinal: { _ in Issue.record("Unexpected copy") })
        c.isAllowed = { true }; c.requirePermissions = { _ in }
        try c.toggle(); defer { c.cancel() }
        try await wait { connecting ? session.started == 1 : c.phase == .listening }
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: DictationWaveMotion.expandedWidth, height: DictationWaveMotion.slotHeight)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let wave = DictationWaveView(frame: rect); window.contentView = wave
        wave.bind(c.waveReadings, reduceMotion: false)
        func pixels() throws -> (core: CGFloat, outer: CGFloat, runs: Int, left: CGFloat, right: CGFloat) {
            let bitmap = try #require(wave.bitmapImageRepForCachingDisplay(in: wave.bounds))
            wave.cacheDisplay(in: wave.bounds, to: bitmap)
            let sx = rect.width / CGFloat(bitmap.pixelsWide), sy = rect.height / CGFloat(bitmap.pixelsHigh)
            var core: CGFloat = 0, outer: CGFloat = 0, runs = 0, wasInk = false
            var left = rect.maxX, right = rect.minX
            for x in 2..<(bitmap.pixelsWide - 2) {
                let d = abs((CGFloat(x) + 0.5) * sx - rect.midX)
                var ink = false
                // Measure the raised stems, not the low-alpha colour passing between them.
                for y in 0..<bitmap.pixelsHigh where (bitmap.colorAt(x: x,y: y)?.alphaComponent ?? 0) > 0.5 {
                    let h = abs((CGFloat(y) + 0.5) * sy - rect.midY); ink = true
                    if d < 23 { core = max(core,h) }
                    if (44...75).contains(d) { outer = max(outer,h) }
                }
                if ink {
                    if !wasInk { runs += 1 }
                    left = min(left, CGFloat(x) * sx); right = CGFloat(x+1) * sx
                }
                wasInk = ink
            }
            return (core,outer,runs,left,right)
        }
        let rest = try pixels()
        #expect(rest.runs == 31 && rest.core <= 2 && rest.outer <= 2)
        #expect(rest.left < 6 && rest.right > rect.width - 6)
        let samples = (0..<320).map { i in Int16((583.4 * sin(2 * .pi * Double(i) / 64)).rounded()).littleEndian }
        let audio = samples.withUnsafeBytes { Data($0) }, zero = Data(repeating: 0, count: 640)
        var peak = rest.core, outer = rest.outer
        for _ in 0..<8 {
            mic.box.append(audio); mic.box.append(audio)
            try await Task.sleep(for: .milliseconds(40))
            let frame = try pixels()
            peak = max(peak,frame.core); outer = max(outer,frame.outer)
            #expect(frame.runs == rest.runs && abs(frame.left-rest.left) <= 1 && abs(frame.right-rest.right) <= 1)
        }
        #expect(peak - rest.core >= 3 && outer - rest.outer >= 2 && wave.isAnimating)
        #expect(connecting ? (c.phase == .connecting && session.sentBytes == 0) : (c.phase == .listening && session.sentBytes > 0))
        mic.box.append(zero); mic.box.append(zero)
        try await wait { c.waveReadings.value.rms == 0 }
        try await wait { !wave.isAnimating }
        let end = try pixels()
        #expect(end == rest)
        c.cancel(); mic.box.append(audio); mic.box.append(audio)
        #expect(c.waveReadings.value == .quiet && !wave.isAnimating && c.history.entries.isEmpty)
    }

    @Test @MainActor func clipboardReceiptIsStaticNonactivatingAndReleasedOnTimeoutOrNextSession() async throws {
        _ = NSApplication.shared
        let d = Dependencies(), c = d.controller(showsHUD: true)
        d.unsupported = true; c.isAllowed = { true }; c.requirePermissions = { _ in }
        defer { c.cancel() }
        for round in 0..<2 {
            let testProcess = ProcessInfo.processInfo.processIdentifier
            let startedInBackground = NSWorkspace.shared.frontmostApplication?.processIdentifier != testProcess
            let key = NSApp.keyWindow
            try c.toggle(); try await wait { c.phase == .listening }
            let window = try #require(NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue == "doubao.dictation.hud" })
            let frame = window.frame
            d.sessions[round].onTranscript?("只有草稿会淡入")
            c.stopRecording(); try await wait { c.phase == .idle }
            #expect(window.isVisible && window.frame == frame && window.ignoresMouseEvents && !window.canBecomeKey)
            #expect(window.contentView != nil && !(window.contentView is DictationHUDStage))
            #expect(NSApp.keyWindow === key)
            if startedInBackground {
                #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier != testProcess)
            }
            #expect(d.copies.count == round + 1 && d.microphones[round].stopped > 0 && d.sessions[round].cancelled > 0)
            if round == 0 { try await wait { !window.isVisible } }
            else { try c.toggle(); #expect(!window.isVisible); c.cancel() }
            #expect(window.contentView == nil)
        }
    }

    enum Outcome: CaseIterable, Sendable {
        case noFieldToField, fieldToTwin, movedBeforeFinal, editedBeforeFinal, fieldToNone, readOnly,
             focusRace, caretRace, editRace, lostACK, copyFailure, cancel, empty
    }
    @Test(arguments: Outcome.allCases) @MainActor func realTextViewsAndPrivateBoardRouteOnlyTheFinal(_ outcome: Outcome) async throws {
        let root = temporary(), prefs = root.appendingPathComponent("test.json")
        defer { try? FileManager.default.removeItem(at: root) }
        let field = FixtureEditor(), session = Session(), mic = Microphone(), command = UUID()
        let board = NSPasteboard.withUniqueName(), sentinel = "测试夹具的原剪贴板"
        defer { board.releaseGlobally() }
        try DictationClipboard.write(sentinel, to: board)
        let initialCount = board.changeCount
        var copies = 0, captures = 0
        if outcome == .noFieldToField { field.active = nil }
        let c = DoubaoDictationController(preferencesURL: prefs, showsHUD: false, deliveryBudget: .milliseconds(240),
            makeSession: { _ in session }, makeMicrophone: { mic },
            makeTarget: {
                captures += 1
                let bound = try field.capture()
                // Change *after* the final resolved its destination and before the first event.
                switch outcome {
                case .focusRace: field.active = field.twin
                case .caretRace: field.field.setSelectedRange(NSRange(location: 0, length: 0))
                case .editRace: field.field.string = "用户在投递时编辑"
                default: break
                }
                return bound
            }, copyFinal: { text in
                copies += 1
                if outcome == .copyFailure { throw PluginError.invalid("模拟剪贴板不可用") }
                try DictationClipboard.putFinal(text, on: board)
            })
        c.isAllowed = { true }; c.requirePermissions = { _ in }; c.hasInsertionAccess = { true }
        try c.holdPressed(command); defer { c.cancel() }
        try await wait { c.phase == .listening }
        let original = field.field.string, selection = field.field.selectedRange()
        for i in 1...35 {
            let update = "草稿" + String(i); session.onTranscript?(update)
            #expect(c.bubblePreview == update && field.insertions.isEmpty && captures == 0 && copies == 0)
            #expect(field.field.string == original && field.field.selectedRange() == selection && board.changeCount == initialCount)
        }
        if outcome == .cancel {
            c.cancel()
            #expect(captures == 0 && field.insertions.isEmpty && copies == 0 && board.changeCount == initialCount)
            #expect(session.finished == 0 && c.history.entries.isEmpty); return
        }
        session.finishUpdates = ["收尾修订"]; session.finishDelay = .milliseconds(120)
        session.finalText = outcome == .empty ? "" : String(repeating: "定稿😀", count: 40) + "。\n第二行。"
        c.holdReleased(command); c.holdReleased(command)
        try await wait { c.bubblePreview == "收尾修订" }
        #expect(captures == 0 && copies == 0 && field.insertions.isEmpty && board.changeCount == initialCount)
        switch outcome {
        case .noFieldToField: field.active = field.field
        case .fieldToTwin: field.active = field.twin
        case .movedBeforeFinal: field.field.setSelectedRange(NSRange(location: 0, length: 0))
        case .editedBeforeFinal: field.field.string = "改选新的文字"; field.field.setSelectedRange(NSRange(location: 2, length: 2))
        case .fieldToNone, .copyFailure: field.active = nil
        case .readOnly: field.field.isEditable = false
        case .lostACK: field.loseACK = true
        default: break
        }
        let chosen = field.active, before = chosen?.string, range = chosen?.selectedRange()
        try await wait { c.phase == .idle }
        if outcome == .empty {
            #expect(captures == 0 && copies == 0 && field.insertions.isEmpty && board.changeCount == initialCount)
            #expect(c.history.entries.isEmpty && c.resultText == "收尾修订"); return
        }
        try await wait { c.history.entries.count == 1 }
        let id = try #require(c.finalResultID)
        #expect(try await c.history.text(for: id) == session.finalText)
        #expect(captures == 1 && c.bubblePreview.isEmpty && c.resultText == session.finalText && session.finished == 1)
        if [.noFieldToField, .fieldToTwin, .movedBeforeFinal, .editedBeforeFinal, .lostACK].contains(outcome) {
            let view = try #require(chosen), range = try #require(range), before = try #require(before)
            let safe = DictationTextTarget.keyboardSafeText(session.finalText, preservingLineBreaks: true)
            #expect(view.string == (before as NSString).replacingCharacters(in: range, with: safe))
            #expect(view.selectedRange() == NSRange(location: range.location + safe.utf16.count, length: 0))
            let untouched = view === field.twin ? field.field : field.twin
            #expect(untouched.string == original && untouched.selectedRange() == selection && field.insertions == [safe])
            if outcome != .lostACK {
                #expect(c.notice.isEmpty && copies == 0 && board.changeCount == initialCount && board.string(forType: .string) == sentinel)
                return
            }
            #expect(c.notice.contains("粘贴前请核对"))
        } else {
            #expect(field.insertions.isEmpty && field.twin.string == original && field.twin.selectedRange() == selection)
            #expect(field.field.string == (outcome == .editRace ? "用户在投递时编辑" : original))
            if outcome == .caretRace { #expect(field.field.selectedRange() == NSRange(location: 0, length: 0)) }
        }
        #expect(copies == 1 && c.acknowledgedTextLength == 0)
        if outcome == .copyFailure {
            #expect(board.changeCount == initialCount && c.notice.contains("未能复制") && !c.notice.contains("已复制"))
        } else {
            #expect(board.string(forType: .string) == session.finalText && board.changeCount != initialCount)
            #expect(board.types?.contains(.init("org.nspasteboard.AutoGeneratedType")) == true && c.notice.contains("已复制"))
        }
    }

    @MainActor private final class FixtureEditor: DictationEditor {
        let field = NSTextView(), twin = NSTextView()
        let allowsLineBreaks = true
        var active: NSTextView?, bound: NSTextView?
        var insertions: [String] = [], loseACK = false
        init() {
            active = field
            for view in [field,twin] {
                view.isRichText = false; view.isAutomaticTextReplacementEnabled = false
                view.string = "前😀选中后"; view.setSelectedRange(NSRange(location: 3, length: 2))
            }
        }
        func capture() throws -> DictationTextTarget {
            guard let active, active.isEditable else { throw DictationTargetError.unavailable }
            bound = active
            return try DictationTextTarget(editor: self, snapshot: read())
        }
        func validateFocus() throws {
            guard let bound, active === bound, bound.isEditable else { throw DictationTargetError.changed }
        }
        func read() throws -> DictationEditorSnapshot {
            try validateFocus()
            let view = try #require(bound)
            return .init(value: view.string, selection: view.selectedRange())
        }
        func snapshot() throws -> DictationEditorSnapshot {
            if loseACK && !insertions.isEmpty { throw DictationTargetError.unavailable }
            return try read()
        }
        func insert(_ text: String, replacing expected: DictationEditorSnapshot) throws {
            guard try read().matches(expected) else { throw DictationTargetError.changed }
            let source = try #require(CGEventSource(stateID: .privateState))
            let event = try DictationUnicodeInput.keyDown(text, source: source)
            let characters = try #require(NSEvent(cgEvent: event)?.characters)
            insertions.append(characters)
            bound?.insertText(characters, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    @Test @MainActor func speechFeatureActionsAndPermissionsAreDisjointFromCapture() {
        let speech = SpeechFeature()
        #expect(speech.featureID == .speech)
        #expect(FeatureID.speech.requiredPermissions == [.microphone, .accessibility])
        #expect(!CapturePluginActions.all.contains(.toggleDoubaoDictation))
        #expect(!CapturePluginActions.all.contains(.holdDoubaoDictation))
        #expect(!CapturePluginActions.all.contains(.cancelDoubaoDictation))
    }

    @Test @MainActor func providerSelectionSurvivesRestartAndAppliesOnlyToTheNextRecording() async throws {
        let folder = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let preferencesURL = folder.appendingPathComponent("dictation.json")
        try Data(#"{"maximumSeconds":60,"inputDeviceUID":"test.input","compatibilityPaste":true}"#.utf8)
            .write(to: preferencesURL)
        let dependencies = Dependencies()
        let controller = dependencies.controller(preferencesURL: preferencesURL)
        controller.isAllowed = { true }
        controller.requirePermissions = { _ in }

        #expect(controller.preferences == .init(maximumSeconds: 60, inputDeviceUID: "test.input", compatibilityPaste: true))
        try controller.toggle()
        try await wait { controller.phase == .listening }
        #expect(dependencies.providers == [.doubao])

        var settings = controller.preferences
        settings.provider = .wechat
        #expect(throws: PluginError.self) { try controller.savePreferences(settings) }
        #expect(controller.preferences.provider == .doubao)
        controller.cancel()
        try controller.savePreferences(settings)

        let reopened = dependencies.controller(preferencesURL: preferencesURL)
        reopened.isAllowed = { true }
        reopened.requirePermissions = { _ in }
        #expect(reopened.preferences == settings)
        try reopened.toggle()
        try await wait { reopened.phase == .listening }
        #expect(dependencies.providers == [.doubao, .wechat])
        #expect(dependencies.sessions.map(\.started) == [1, 1])
        #expect(dependencies.microphones.last?.configuredUID == "test.input")
        reopened.cancel()
        #expect(dependencies.sessions.map(\.cancelled) == [1, 1])
    }

    @Test @MainActor func wechatFastWakeDefaultsOffAndTracksLaunchToggleProviderDisableAndQuit() async throws {
        @MainActor final class FakeStandby: WeChatStandbyControlling {
            var status: WeChatStandbyStatus = .off
            var onStatusChange: ((WeChatStandbyStatus) -> Void)?
            var updates: [Bool] = []
            var teardowns: [Bool] = []

            func update(enabled: Bool) {
                updates.append(enabled)
                let next: WeChatStandbyStatus = enabled ? .ready : .off
                if status != next {
                    status = next
                    onStatusChange?(next)
                }
            }

            func teardown(clearCredentials: Bool) {
                teardowns.append(clearCredentials)
                if status != .off {
                    status = .off
                    onStatusChange?(.off)
                }
            }
        }

        // Legacy JSON without wechatFastWake must never silently opt in.
        let legacy = Data(#"{"maximumSeconds":60,"provider":"wechat"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationPreferences.self, from: legacy)
        #expect(decoded == .init(maximumSeconds: 60, provider: .wechat, wechatFastWake: false))

        let folder = temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let deps = Dependencies()
        let standby1 = FakeStandby()
        var factoryCalls = 0

        let speech1 = SpeechFeature(factory: { url in
            factoryCalls += 1
            return deps.controller(preferencesURL: url, wechatStandby: standby1)
        })
        let store1 = AppStore(
            runtime: FeatureRuntimeRegistry([speech1]),
            directory: folder,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: .init(register: { _, _ in {} })
        )
        // Fresh Doubao install: launch must not instantiate controller or pre-warm WeChat.
        await store1.launch(arguments: [])
        #expect(factoryCalls == 0 && standby1.updates.isEmpty)

        // Enable WeChat + fast-wake in preferences: standby turns on and propagates status.
        let controller1 = speech1.controller(in: store1)
        #expect(controller1.wechatStandbyStatus == .off)
        var settings = controller1.preferences
        settings.provider = .wechat
        settings.wechatFastWake = true
        try controller1.savePreferences(settings)
        #expect(standby1.updates.last == true && controller1.wechatStandbyStatus == .ready)
        #expect(deps.microphones.isEmpty && deps.sessions.isEmpty)

        // Switching to Doubao immediately tears down WeChat standby and credentials.
        settings.provider = .doubao
        try controller1.savePreferences(settings)
        #expect(standby1.teardowns.last == true && controller1.wechatStandbyStatus == .off)

        // Turn WeChat + fast-wake back on and verify restart auto-warms on .didLaunch without opening UI or mic.
        settings.provider = .wechat
        settings.wechatFastWake = true
        try controller1.savePreferences(settings)
        #expect(standby1.updates.last == true)
        #expect(await store1.prepareForQuit())
        #expect(standby1.teardowns.last == true && controller1.wechatStandbyStatus == .off)

        let standby2 = FakeStandby()
        var factoryCalls2 = 0
        let speech2 = SpeechFeature(factory: { url in
            factoryCalls2 += 1
            return deps.controller(preferencesURL: url, wechatStandby: standby2)
        })
        let store2 = AppStore(
            runtime: FeatureRuntimeRegistry([speech2]),
            directory: folder,
            permissions: permissionCenter(),
            ordinaryHotKeyDriver: .init(register: { _, _ in {} })
        )
        await store2.launch(arguments: [])
        #expect(factoryCalls2 == 1 && standby2.updates.last == true && deps.microphones.isEmpty)

        // Disabling Speech immediately tears down standby; re-enabling restores it.
        store2.setEnabled(.speech, false)
        #expect(standby2.teardowns.last == true && speech2.controller(in: store2).wechatStandbyStatus == .off)

        store2.setEnabled(.speech, true)
        #expect(standby2.updates.last == true && speech2.controller(in: store2).wechatStandbyStatus == .ready)

        // Turning off fast-wake toggle disables standby cleanly.
        var offSettings = speech2.controller(in: store2).preferences
        offSettings.wechatFastWake = false
        try speech2.controller(in: store2).savePreferences(offSettings)
        #expect(standby2.updates.last == false && speech2.controller(in: store2).wechatStandbyStatus == .off)
        #expect(await store2.prepareForQuit())
    }

    @Test @MainActor func historyKeepsTheNewestHundredAcrossRestartAndCopiesTheFullText() async throws {
        let root = temporary(), prefs = root.appendingPathComponent("test.dictation.json")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = DictationHistory(preferencesURL: prefs)
        await history.load()
        #expect(history.limit == 100 && history.entries.isEmpty && history.isLoaded)
        #expect(!FileManager.default.fileExists(atPath: DictationHistory.directory(for: prefs).path))
        let full = String(repeating: "这是测试。😀", count: 80) + "\n原始文本结尾"
        let firstID = UUID(), lastID = UUID()
        for index in 0...100 {
            await history.record(id: index == 0 ? firstID : (index == 100 ? lastID : UUID()),
                                 text: index == 100 ? full : "第\(index)条")
        }
        let reopened = DictationHistory(preferencesURL: prefs)
        await reopened.load()
        #expect(reopened.entries.count == 100 && reopened.entries.first?.id == lastID)
        #expect(reopened.entries.last?.preview == "第1条" && reopened.entries.first?.preview != full)
        await #expect(throws: PluginError.self) { try await reopened.text(for: firstID) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await DictationClipboard.copy(lastID, from: reopened, to: board)
        #expect(board.string(forType: .string) == full)
    }

    @Test @MainActor func historyLimitChangesTrimImmediatelyWithoutResurrectingOldText() async throws {
        let root = temporary(), prefs = root.appendingPathComponent("test.dictation.json")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = DictationHistory(preferencesURL: prefs), a = UUID(), b = UUID()
        await history.record(id: a, text: "相同文字"); await history.record(id: b, text: "相同文字")
        await history.record(id: UUID(), text: " \n ")
        #expect(history.entries.map(\.id) == [b, a])
        try await history.setLimit(1)
        #expect(history.entries.map(\.id) == [b])
        for invalid in [-1, DictationHistory.limits.upperBound + 1] {
            await #expect(throws: PluginError.self) { try await history.setLimit(invalid) }
        }
        let reopened = DictationHistory(preferencesURL: prefs)
        await reopened.load()
        #expect(reopened.limit == 1 && reopened.entries.map(\.id) == [b])
        try await reopened.setLimit(0)
        await reopened.record(id: UUID(), text: "不应保存")
        try await reopened.setLimit(36)
        #expect(reopened.entries.isEmpty)
        await reopened.record(id: UUID(), text: "新结果")
        try await reopened.clear()
        let cleared = DictationHistory(preferencesURL: prefs)
        await cleared.load()
        #expect(cleared.limit == 36 && cleared.entries.isEmpty)
    }

    @Test @MainActor func unreadableHistoryDoesNotClobberTheFileOrPreventDictation() async throws {
        let root = temporary(), prefs = root.appendingPathComponent("test.dictation.json")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = DictationHistory.directory(for: prefs)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("records.sqlite3"), original = Data("not a database".utf8)
        try original.write(to: file)
        let dependencies = Dependencies(), controller = dependencies.controller(preferencesURL: prefs)
        controller.isAllowed = { true }; controller.requirePermissions = { _ in }
        await controller.history.load()
        #expect(controller.history.issue != nil && !controller.history.isLoaded)
        try controller.toggle(); try await wait { controller.phase == .listening }
        controller.stopRecording(); try await wait { controller.phase == .idle }
        #expect(controller.lastResult == dependencies.sessions[0].finalText)
        try await wait { controller.history.issue?.contains("未能保存") == true }
        #expect(controller.history.entries.isEmpty)
        #expect(try Data(contentsOf: file) == original)
    }

    @MainActor private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw PluginError.invalid("等待模拟听写状态超时。")
    }
    private func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    @MainActor private func permissionCenter() -> HostPermissionCenter {
        HostPermissionCenter(drivers: [HostPermissionID.microphone, .accessibility].map { id in
            HostPermissionDriver(descriptor: .init(id: id, title: id.rawValue, summary: "测试", symbol: "checkmark"),
                                 status: { .authorized }, request: {}, openSettings: {})
        })
    }

    @MainActor private final class EscapeKeys {
        static let bare = "\(kVK_Escape):0"
        static let withCommand = "\(kVK_Escape):\(cmdKey)"
        var occupied: Set<String> = []
        var handlers: [String: @MainActor (Bool) -> Void] = [:]
        var driver: HotKeyManager.Driver {
            .init(register: { [self] key, callback in
                let id = key.identity
                guard handlers[id] == nil, !occupied.contains(id) else { throw PluginError.invalid("模拟快捷键占用") }
                handlers[id] = callback
                return { [self] in handlers.removeValue(forKey: id) }
            })
        }
    }

    private struct PasteTarget: DictationFallbackPasting {
        let send: (String) -> DictationPasteFallback.Result
        func deliver(_ text: String) throws -> DictationPasteFallback.Result { send(text) }
    }

    @MainActor private final class Dependencies {
        var sessions: [Session] = []
        var providers: [DictationProvider] = []
        var microphones: [Microphone] = []
        let target = Target()
        var targetCaptures = 0, insertionChecks = 0, insertionAccess = true
        var copies: [String] = [], pastes: [(String, pid_t)] = []
        var foreground: pid_t = 123, pasteWindow = 1
        var focusNotExposed = false, secure = false, unsupported = false, suspendStart = false
        var startDelay: Duration = .zero
        var recognitionBudget: Duration = .seconds(18), deliveryBudget: Duration = .seconds(4)
        var acceptsEarlyAudio = false
        var startFailure: Error?
        func controller(
            preferencesURL: URL? = nil,
            showsHUD: Bool = false,
            wechatStandby: (any WeChatStandbyControlling)? = nil
        ) -> DoubaoDictationController {
            let controller = DoubaoDictationController(preferencesURL: preferencesURL, showsHUD: showsHUD, recognitionBudget: recognitionBudget, deliveryBudget: deliveryBudget, makeSession: { [self] provider in
                providers.append(provider)
                let session = Session()
                session.suspendStart = suspendStart
                session.startDelay = startDelay
                session.acceptsAudioBeforeStartCompletes = acceptsEarlyAudio
                session.startFailure = startFailure
                sessions.append(session)
                return session
            }, makeMicrophone: { [self] in
                let microphone = Microphone(); microphones.append(microphone); return microphone
            }, makeTarget: { [self] in
                targetCaptures += 1
                if secure { throw DictationTargetError.secure }
                if unsupported { throw DictationTargetError.unavailable }
                if focusNotExposed { throw DictationTargetError.focusNotExposed }
                return target
            }, copyFinal: { [self] in copies.append($0) }, makePasteTarget: { [self] in
                let pid = foreground, window = pasteWindow
                return PasteTarget { [self] text in
                    guard foreground == pid, pasteWindow == window else { return .notAttempted }
                    pastes.append((text, pid)); return .sent
                }
            }, wechatStandby: wechatStandby)
            controller.hasInsertionAccess = { [self] in insertionChecks += 1; return insertionAccess }
            return controller
        }
        func allowedController() -> DoubaoDictationController {
            let result = controller(); result.isAllowed = { true }; result.requirePermissions = { _ in }; return result
        }
    }
    @MainActor private final class Session: DictationSpeechSession {
        var onTranscript: ((String) -> Void)?
        var onRecognitionProgress: (() -> Void)?
        var onFailure: ((Error) -> Void)?
        var started = 0, cancelled = 0, finished = 0, sentBytes = 0
        var acceptsAudioBeforeStartCompletes = false
        var suspendStart = false
        var finalText = "下午 3 点。"
        var finishUpdates: [String] = []
        var finishUpdateInterval: Duration = .milliseconds(20)
        var finishDelay: Duration = .zero
        var startDelay: Duration = .zero, sendDelay: Duration = .zero
        var startCompleted = 0, sentBeforeStartCompleted = 0
        var startFailure: Error?
        func start() async throws {
            started += 1
            if suspendStart { try await Task.sleep(for: .seconds(60)) }
            if startDelay > .zero { try await Task.sleep(for: startDelay) }
            if let startFailure { throw startFailure }
            startCompleted += 1
        }
        func send(_ pcm: Data) async throws {
            sentBytes += pcm.count
            if startCompleted == 0 { sentBeforeStartCompleted += 1 }
            if sendDelay > .zero { try await Task.sleep(for: sendDelay) }
        }
        func finish() async throws -> String {
            finished += 1
            for text in finishUpdates { onTranscript?(text); try await Task.sleep(for: finishUpdateInterval) }
            if finishDelay > .zero { try await Task.sleep(for: finishDelay) }
            if !finalText.isEmpty { onTranscript?(finalText) }
            return finalText
        }
        func cancel() { cancelled += 1; onTranscript = nil; onRecognitionProgress = nil; onFailure = nil }
    }
    @MainActor private final class Microphone: DictationAudioSource {
        var started = 0, stopped = 0
        var buffered = Data()
        var configuredUID: String?
        var currentDiagnostics: DictationAudioDiagnostics?
        var diagnostics: DictationAudioDiagnostics? { currentDiagnostics }
        func configureInputDevice(_ uid: String?) throws { configuredUID = uid }
        func start() throws { started += 1; buffered = Data(repeating: 0, count: 640) }
        func read() throws -> (pcm: Data, level: Float) { let value = buffered; buffered = Data(); return (value, 0) }
        func setStreaming() {}
        func validateBuffer() throws {}
        func stop() { stopped += 1 }
    }
    @MainActor private final class Target: DictationFinalInserting {
        var writes: [String] = []
        var changed = false
        var delay: Duration = .zero
        private(set) var finalCalls = 0
        var blockFinal = false
        var blockedFinal: CheckedContinuation<Void, Never>?
        func commitFinal(_ text: String) async throws {
            finalCalls += 1
            if blockFinal {
                blockFinal = false
                await withCheckedContinuation { blockedFinal = $0 }
                try Task.checkCancellation()
            }
            if delay > .zero { try await Task.sleep(for: delay) }
            try Task.checkCancellation()
            if changed { throw DictationTargetError.changed }
            writes.append(text)
        }
    }
}
