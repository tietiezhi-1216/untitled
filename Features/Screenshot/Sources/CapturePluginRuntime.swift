import AppKit
import Carbon
import UntitledCore

extension ActionKind {
    package static let captureRegion = Self(rawValue: "captureRegion")
    package static let captureWindow = Self(rawValue: "captureWindow")
    package static let captureScreen = Self(rawValue: "captureScreen")
    package static let captureScrolling = Self(rawValue: "captureScrolling")
    package static let captureRecording = Self(rawValue: "captureRecording")
    package static let pinSelection = Self(rawValue: "pinSelection")
    package static let togglePins = Self(rawValue: "togglePins")
    package static let captureHistory = Self(rawValue: "captureHistory")
    package static let pinClipboard = Self(rawValue: "pinClipboard")
    package static let captureDelayed = Self(rawValue: "captureDelayed")
    package static let captureAndCopy = Self(rawValue: "captureAndCopy")
    package static let captureLastRegion = Self(rawValue: "captureLastRegion")
    package static let restorePin = Self(rawValue: "restorePin")
    package static let closePins = Self(rawValue: "closePins")
    package static let hideOtherPins = Self(rawValue: "hideOtherPins")
    package static let togglePinClickThrough = Self(rawValue: "togglePinClickThrough")
    package static let cyclePinGroup = Self(rawValue: "cyclePinGroup")
    package static let pinFiles = Self(rawValue: "pinFiles")
    package static let toggleCaptureHotKeys = Self(rawValue: "toggleCaptureHotKeys")
}

@MainActor package final class CaptureFeature: FeatureModule {
    package let featureID: FeatureID = .screenshot
    package let actions = CapturePluginActions.all
    package var actionPresentation: [ActionKind: ActionPresentation] { CapturePluginActions.presentation }

    package var defaultCommands: [AppCommand] {
        [
            AppCommand(
                featureID: .screenshot, templateID: "capture.region", title: "区域截图",
                action: .captureRegion,
                hotKey: HotKey(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey), key: "A")
            ),
            AppCommand(
                featureID: .screenshot, templateID: "capture.pinSelection", title: "贴图选区",
                action: .pinSelection,
                hotKey: HotKey(keyCode: UInt32(kVK_ANSI_T), modifiers: UInt32(optionKey), key: "T")
            ),
            AppCommand(
                featureID: .screenshot, templateID: "capture.restorePin", title: "恢复贴图",
                action: .restorePin,
                hotKey: HotKey(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(optionKey | shiftKey), key: "R")
            ),
        ]
    }

    private let directory: URL?
    private let usesLiveHistory: Bool
    private let usesLiveMouseRouting: Bool
    private let factory: (URL?) -> ScreenshotController
    private var controller: ScreenshotController?
    package private(set) var shortcutsPaused = false

    package var isRecording: Bool { controller?.isRecording == true }
    package var isBusy: Bool { controller?.busy == true }

    package init(
        directory: URL? = nil,
        usesLiveHistory: Bool = true,
        usesLiveMouseRouting: Bool = true,
        factory: ((URL?) -> ScreenshotController)? = nil
    ) {
        self.directory = directory
        self.usesLiveHistory = usesLiveHistory
        self.usesLiveMouseRouting = usesLiveMouseRouting
        self.factory = factory ?? { ScreenshotController(directory: $0) }
    }

    func screenshots(in host: AppStore) -> ScreenshotController {
        if let controller { return controller }
        let viewModel = factory(directory)
        viewModel.didCopyPNG = { [weak host] data, count in
            host?.publishRuntimeEvent(.copiedImage(data, changeCount: count))
        }
        viewModel.reportError = { [weak host] in host?.errorMessage = $0 }
        if let error = viewModel.errorMessage { host.errorMessage = error }
        viewModel.canUseFeatures = { [weak host] in host?.isEnabled(.screenshot) == true }
        controller = viewModel
        if host.isEnabled(.screenshot) { configureMouse(viewModel, in: host) }
        viewModel.pinManager.activate()
        return viewModel
    }

    private func configureMouse(_ screenshot: ScreenshotController, in host: AppStore) {
        guard usesLiveMouseRouting else { screenshot.globalMouse.stop(); return }
        screenshot.configureGlobalMouse(
            permissions: host.permissionClient(for: .screenshot),
            allowed: { [weak self] in self?.shortcutsPaused == false && !HotKeyRecordingSession.isRecording }
        )
    }

    package func receive(_ event: FeatureRuntimeEvent, in host: AppStore) {
        switch event {
        case .featuresChanged:
            let cleanup = usesLiveHistory && host.isEnabled(.screenshot)
            if cleanup { screenshots(in: host).setHistoryCleanupActive(true) }
            else { controller?.setHistoryCleanupActive(false) }
        case .willLaunch:
            if host.isEnabled(.screenshot) { screenshots(in: host).pinManager.activate() }
        case .willReloadShortcuts:
            if host.isEnabled(.screenshot) {
                if let controller { configureMouse(controller, in: host) }
                else if usesLiveMouseRouting && UserDefaults.standard.bool(forKey: "capture.mouse.enabled") {
                    _ = screenshots(in: host)
                }
            } else {
                controller?.globalMouse.stop()
            }
        default: break
        }
    }

    package func didSetEnabled(_ enabled: Bool, in host: AppStore) {
        if !enabled {
            controller?.deactivate()
        } else {
            controller?.pinManager.activate()
            controller?.objectWillChange.send()
        }
    }

    package func prepareForQuit() async -> Bool { await controller?.prepareForQuit() ?? true }

    package func includesShortcut(_ command: AppCommand) -> Bool {
        !actions.contains(command.action) || !shortcutsPaused || command.action == .toggleCaptureHotKeys
    }

    package func shortcutRegistration(for command: AppCommand, key: HotKey) -> FeatureShortcutRegistration {
        if command.action == .pinSelection, key.mouseButton == nil, !key.isStandaloneModifier { return .window }
        return .shared
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        try await perform(command.action, in: host)
    }

    package func perform(_ action: ActionKind, in host: AppStore) async throws {
        guard actions.contains(action), host.isEnabled(.screenshot) else {
            throw PluginError.invalid("请先启用截图与录屏。")
        }
        if action == .toggleCaptureHotKeys {
            shortcutsPaused.toggle()
            host.refreshShortcutBindings()
            return
        }
        guard controller?.shouldIgnoreCaptureRequest(action) != true else { return }
        let client = host.permissionClient(for: .screenshot)
        if !(action == .captureRecording && controller?.isRecording == true) {
            try client.require(CapturePermissionRequirements.permissions(for: action))
        }
        let screenshot = screenshots(in: host)
        screenshot.showHistory = { [weak host] in
            host?.requestedFeature = .screenshot
            host?.showMainWindow()
        }
        let live = Set(CaptureSelectionLiveAction.allCases)
        try await screenshot.perform(
            action,
            permissions: client,
            liveActions: live,
            pinShortcutMatches: { [weak host] keyCode, modifiers in
                host?.matchesWindowShortcut(keyCode: keyCode, modifiers: modifiers, action: .pinSelection, feature: .screenshot) == true
            }
        ) { [weak host] _ in host?.isEnabled(.screenshot) == true }
    }
}

enum CapturePluginActions {
    private static let labels: [ActionKind: ActionPresentation] = [
        .captureRegion: .init(title: "区域截图", symbol: "viewfinder"),
        .captureWindow: .init(title: "窗口截图", symbol: "macwindow"),
        .captureScreen: .init(title: "全屏截图", symbol: "display"),
        .captureScrolling: .init(title: "滚动长截图", symbol: "scroll"),
        .captureRecording: .init(title: "开始或停止录屏", symbol: "record.circle"),
        .pinSelection: .init(title: "贴图选区", symbol: "pin"),
        .togglePins: .init(title: "显示或隐藏贴图", symbol: "pin.slash"),
        .captureHistory: .init(title: "截图历史", symbol: "clock"),
        .pinClipboard: .init(title: "剪贴板贴图", symbol: "doc.on.clipboard"),
        .captureDelayed: .init(title: "延时截图", symbol: "timer"),
        .captureAndCopy: .init(title: "截图并复制", symbol: "doc.on.doc"),
        .captureLastRegion: .init(title: "重复上次选区", symbol: "arrow.counterclockwise"),
        .restorePin: .init(title: "恢复贴图", symbol: "arrow.uturn.backward"),
        .closePins: .init(title: "关闭全部贴图", symbol: "xmark.circle"),
        .hideOtherPins: .init(title: "隐藏其他贴图", symbol: "eye.slash"),
        .togglePinClickThrough: .init(title: "切换贴图鼠标穿透", symbol: "cursorarrow.rays"),
        .cyclePinGroup: .init(title: "切换贴图分组", symbol: "square.stack"),
        .pinFiles: .init(title: "贴图文件", symbol: "folder"),
        .toggleCaptureHotKeys: .init(title: "暂停或恢复截图快捷键", symbol: "keyboard"),
    ]
    static let all = Set(labels.keys)
    static let presentation = labels
}
