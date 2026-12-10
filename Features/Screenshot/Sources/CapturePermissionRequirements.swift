import Foundation
import UntitledCore

enum CapturePermissionRequirements {
    static func permissions(for action: ActionKind, recordingOptions: UserDefaults = .standard) -> Set<HostPermissionID> {
        switch action {
        case .captureRegion, .captureWindow, .captureScreen, .captureScrolling,
             .captureDelayed, .captureAndCopy, .captureLastRegion:
            return [.screenRecording]
        case .captureRecording:
            var result: Set<HostPermissionID> = [.screenRecording]
            if recordingOptions.bool(forKey: "capture.camera") { result.insert(.camera) }
            if recordingOptions.bool(forKey: "capture.microphone") { result.insert(.microphone) }
            if recordingOptions.bool(forKey: "capture.keystrokes") { result.insert(.inputMonitoring) }
            return result
        default:
            return []
        }
    }
}
