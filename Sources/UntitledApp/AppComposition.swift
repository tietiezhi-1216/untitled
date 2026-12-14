import Foundation
import SwiftUI
import UntitledCore
import UntitledFeatureCapture
import UntitledFeatureMusic
import UntitledFeatureProxy
import UntitledFeatureSharing
import UntitledFeatureSpeech

@MainActor
package final class AppModules {
    package let capture: CaptureFeature
    package let speech: SpeechFeature
    package let sharing: PeripheralSharingFeature
    package let wirelessMic: WirelessMicrophoneFeature
    package let proxy: SingBoxFeature
    package let music = MusicFeature()

    package init(
        capture: CaptureFeature? = nil,
        speech: SpeechFeature? = nil,
        sharing: PeripheralSharingFeature? = nil,
        wirelessMic: WirelessMicrophoneFeature? = nil,
        proxy: SingBoxFeature? = nil
    ) {
        self.capture = capture ?? CaptureFeature()
        self.speech = speech ?? SpeechFeature()
        self.sharing = sharing ?? PeripheralSharingFeature()
        self.wirelessMic = wirelessMic ?? WirelessMicrophoneFeature()
        self.proxy = proxy ?? SingBoxFeature()
    }

    package var all: [any FeatureModule] {
        [capture, speech, sharing, wirelessMic, proxy, music]
    }

    @ViewBuilder
    func workspace(for feature: FeatureID) -> some View {
        switch feature {
        case .screenshot: CaptureFeatureView(feature: capture)
        case .speech: SpeechFeatureView(feature: speech)
        case .peripheralSharing: PeripheralSharingFeatureView(feature: sharing)
        case .wirelessMic: WirelessMicrophoneFeatureView(feature: wirelessMic)
        case .proxy: SingBoxFeatureView(feature: proxy)
        case .music: MusicFeatureView(feature: music)
        case .shortcuts: ShortcutsWorkspaceView()
        }
    }

    package static func isolatedDirectoryForLaunch() -> URL? {
        PeripheralSharingFeature.isolatedDirectoryForLaunch()
    }

    package static func makeStore(
        modules: AppModules = AppModules(),
        directory: URL? = nil,
        permissions: HostPermissionCenter? = nil,
        shortcutDefaults: UserDefaults? = nil,
        priorityHotKeyDriver: PriorityHotKeyDriver? = nil,
        ordinaryHotKeyDriver: HotKeyManager.Driver? = nil,
        sideButtonDriver: PriorityHotKeyDriver? = nil,
        modifierDriver: PriorityHotKeyDriver? = nil,
        priorityRecoverySleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> AppStore {
        let runtime = FeatureRuntimeRegistry(modules.all)
        let permissionCenter = permissions ?? HostPermissionCenter(drivers: SystemPermissionProvider.drivers())
        return AppStore(
            runtime: runtime,
            directory: directory,
            permissions: permissionCenter,
            shortcutDefaults: shortcutDefaults,
            priorityHotKeyDriver: priorityHotKeyDriver,
            ordinaryHotKeyDriver: ordinaryHotKeyDriver,
            sideButtonDriver: sideButtonDriver,
            modifierDriver: modifierDriver,
            priorityRecoverySleep: priorityRecoverySleep
        )
    }
}
