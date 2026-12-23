import AppKit
import SwiftUI
import QuartzCore
@preconcurrency import ScreenCaptureKit
import Darwin
import Testing
import UntitledCore
@testable import UntitledCore
@testable import UntitledFeatureCapture
@testable import UntitledFeatureSharing
@testable import UntitledFeatureSpeech
@testable import UntitledComposition

@Suite(.serialized) @MainActor struct CaptureRequestAdmissionTests {
    private let startActions:[ActionKind]=[.captureRegion,.captureWindow,.captureScreen,.captureScrolling,.captureRecording,.captureDelayed,.captureAndCopy,.captureLastRegion]
    @Test func repeatedStartsAreSilentWithoutExtraPermissionsOrSourceWork() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("CaptureAdmission-"+UUID().uuidString)
        let barrier=ContentBarrier(),service=CaptureService(loadContent:{ try await barrier.load() })
        let controller=ScreenshotController(directory:folder,service:service)
        defer { barrier.failAll();controller.deactivate();try? FileManager.default.removeItem(at:folder) }
        var permissionCalls=0,reports=0,histories=0
        controller.reportError={ _ in reports += 1 };controller.showHistory={ histories += 1 }
        let permission=PluginPermissionClient { _ in permissionCalls += 1 }
        let first=Task { try await controller.perform(.captureRegion,permissions:permission) }
        try await wait { barrier.calls == 1 }
        #expect(controller.busy && permissionCalls == 1)
        for action in startActions {
            #expect(controller.shouldIgnoreCaptureRequest(action))
            try await controller.perform(action,permissions:PluginPermissionClient { _ in Issue.record("Duplicate request checked permissions") })
        }
        try await controller.perform(.captureHistory,permissions:permission)
        #expect(barrier.calls == 1 && permissionCalls == 1 && histories == 1 && reports == 0)
        barrier.fail(1)
        if case .failure(let error)=await first.result { #expect(error is CancellationError) } else { Issue.record("Expected fake cancellation") }
        #expect(!controller.busy && !controller.shouldIgnoreCaptureRequest(.captureRegion))
        let retry=Task { try await controller.perform(.captureRegion,permissions:permission) }
        try await wait { barrier.calls == 2 };barrier.fail(2)
        _=await retry.result
        #expect(!controller.busy && permissionCalls == 2 && reports == 0)
    }
    @Test func pinShortcutWithoutAnActiveSelectionDoesNotCaptureOrCreateAPin() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PinWithoutSelection-" + UUID().uuidString)
        let service = CaptureService(loadContent: {
            Issue.record("Pin shortcut started another capture")
            throw CancellationError()
        })
        let controller = ScreenshotController(directory: folder, service: service, writePNGToPasteboard: { _ in
            Issue.record("Pin shortcut wrote to the clipboard")
            return nil
        })
        defer { controller.deactivate(); try? FileManager.default.removeItem(at: folder) }
        for action in [ActionKind.pinSelection, .pinClipboard] {
            try await controller.perform(action, permissions: PluginPermissionClient { _ in
                Issue.record("Pin shortcut requested permission without a selection")
            })
        }
        #expect(!service.hasActiveCapture && !controller.busy)
        #expect(controller.history.isEmpty && controller.pinManager.records.isEmpty)
    }

    @Test func serviceLeaseRejectsOverlapAndAnOldExitCannotReleaseANewerRequest() async throws {
        let barrier=ContentBarrier(),service=CaptureService(loadContent:{ try await barrier.load() })
        defer { service.cancel();barrier.failAll() }
        let permissions=PluginPermissionClient { _ in }
        let first=Task { try await service.choose(.region,permissions:permissions) }
        try await wait { barrier.calls == 1 }
        #expect(try await service.choose(.window,permissions:permissions) == nil)
        #expect(try await service.repeatRegion(.init(displayID:1,rect:CGRect(x:0,y:0,width:20,height:20)),permissions:permissions) == nil)
        #expect(barrier.calls == 1)
        service.cancel()
        let second=Task { try await service.choose(.region,permissions:permissions) }
        try await wait { barrier.calls == 2 }
        barrier.fail(1);_=await first.result
        #expect(try await service.choose(.screen,permissions:permissions) == nil)
        #expect(barrier.calls == 2)
        barrier.fail(2);_=await second.result
        let third=Task { try await service.choose(.region,permissions:permissions) }
        try await wait { barrier.calls == 3 };barrier.fail(3);_=await third.result
    }
    @Test func mouseCaptureStartupBlocksKeyboardAndOldCancellationCannotReleaseNewMouseWork() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("CaptureMouseAdmission-"+UUID().uuidString)
        let domain="CaptureMouseAdmission-"+UUID().uuidString,defaults=try #require(UserDefaults(suiteName:domain))
        let barrier=ContentBarrier(),service=CaptureService(loadContent:{ try await barrier.load() })
        let mouse=CaptureGlobalMouse(service:service,preferences:{ CaptureGlobalMousePreferences(defaults:defaults) })
        let controller=ScreenshotController(directory:folder,globalMouse:mouse)
        defer { mouse.stop();barrier.failAll();controller.deactivate();defaults.removePersistentDomain(forName:domain);try? FileManager.default.removeItem(at:folder) }
        var allowed=false,completed=0
        let permissions=PluginPermissionClient { _ in }
        mouse.start(isAllowed:{ allowed },permissions:permissions) { _,_ in completed += 1 }
        allowed=true
        mouse.capture(CGRect(x:0,y:0,width:100,height:100),action:.edit)
        try await wait { barrier.calls == 1 }
        #expect(mouse.hasActiveCapture && !controller.busy)
        for action in startActions { try await controller.perform(action,permissions:PluginPermissionClient { _ in Issue.record("Mouse startup leaked a keyboard capture") }) }
        #expect(completed == 0 && barrier.calls == 1)
        mouse.stop()
        allowed=false;mouse.start(isAllowed:{ allowed },permissions:permissions) { _,_ in completed += 1 };allowed=true
        mouse.capture(CGRect(x:0,y:0,width:100,height:100),action:.edit)
        try await wait { barrier.calls == 2 }
        barrier.fail(1);try await Task.sleep(for:.milliseconds(20))
        #expect(mouse.hasActiveCapture && controller.shouldIgnoreCaptureRequest(.captureRegion))
        barrier.fail(2);try await wait { !mouse.hasActiveCapture }
        #expect(completed == 0 && !controller.shouldIgnoreCaptureRequest(.captureRegion))
    }
    private func wait(_ condition:() -> Bool) async throws {
        for _ in 0..<100 { if condition() { return };try await Task.sleep(for:.milliseconds(5)) }
        Issue.record("Fake capture did not reach its expected barrier");throw CancellationError()
    }
    @MainActor private final class ContentBarrier {
        var calls=0
        private var pending:[Int:CheckedContinuation<SCShareableContent,any Error>]=[:]
        func load() async throws -> SCShareableContent {
            calls += 1;let id=calls
            return try await withCheckedThrowingContinuation { pending[id]=$0 }
        }
        func fail(_ id:Int) { pending.removeValue(forKey:id)?.resume(throwing:CancellationError()) }
        func failAll() { let values=Array(pending.values);pending.removeAll();values.forEach { $0.resume(throwing:CancellationError()) } }
    }
}
