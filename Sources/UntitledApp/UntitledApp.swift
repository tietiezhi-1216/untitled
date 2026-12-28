import AppKit
import SwiftUI
import UntitledCore

/// The Xcode application and SwiftPM executable call this same entry.
public enum UntitledLauncher {
    @MainActor public static func launch() { UntitledApp.main() }
}

struct UntitledApp: App {
    @NSApplicationDelegateAdaptor(UntitledAppDelegate.self) private var appDelegate
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @StateObject private var store: AppStore
    @StateObject private var softwareUpdate: HostSoftwareUpdate
    @ViewState private var selection: WorkspaceDestination = .feature(.screenshot)
    private let modules: AppModules

    init() {
        let modules = AppModules()
        self.modules = modules
        let isolatedDirectory = AppModules.isolatedDirectoryForLaunch()
        let store = AppModules.makeStore(modules: modules, directory: isolatedDirectory)
        let update = HostSoftwareUpdate()
        update.prepareForQuit = { [weak store] in await store?.prepareForQuit() ?? true }
        update.restoreAfterQuitFailed = { [weak store] in store?.cancelPreparedQuit() }
        _store = StateObject(wrappedValue: store)
        _softwareUpdate = StateObject(wrappedValue: update)
    }

    var body: some Scene {
        Window(HostInfo.name, id: "main") {
            MainWindowView(selection: $selection, modules: modules, softwareUpdate: softwareUpdate)
                .environmentObject(store)
                .onAppear { [store, appDelegate] in
                    appDelegate.prepareForQuit = { [weak store] in await store?.prepareForQuit() ?? true }
                    appDelegate.showMainWindow = { [weak store] in store?.showMainWindow() }
                    let update = softwareUpdate
                    appDelegate.prepareForTermination = { [weak update] in update?.prepareForTermination() }
                    appDelegate.shouldTerminateImmediately = { [weak update] in update?.readyToTerminateAfterInstall == true }
                    update.startBackgroundUpdates()
                    guard !appDelegate.handledLaunchArguments else { return }
                    appDelegate.handledLaunchArguments = true
                    let arguments = ProcessInfo.processInfo.arguments
                    Task { await store.launch(arguments: arguments) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 660)
        .onChange(of: appearance, initial: true) { _, appearance in
            NSApplication.shared.appearance = appearance.appKitAppearance
        }

        Settings {
            SettingsWorkspaceView(permissions: store.permissions, showsHeader: false, softwareUpdate: softwareUpdate)
                .environmentObject(store)
                .frame(width: 580, height: 500)
        }

        MenuBarExtra(HostInfo.name, systemImage: "scribble") {
            MenuBarPopoverView(modules: modules, softwareUpdate: softwareUpdate) { destination in
                selection = destination
            }
            .environmentObject(store)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor final class UntitledAppDelegate: NSObject, NSApplicationDelegate {
    var prepareForQuit: (() async -> Bool)?
    var prepareForTermination: (() -> Void)?
    var shouldTerminateImmediately: (() -> Bool)?
    var showMainWindow: (() -> Void)?
    var handledLaunchArguments = false
    private var finishing = false

    func applicationWillTerminate(_ notification: Notification) {
        prepareForTermination?()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let showMainWindow else { return true }
        showMainWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shouldTerminateImmediately?() == true { return .terminateNow }
        guard let prepareForQuit else { return .terminateNow }
        guard !finishing else { return .terminateLater }
        finishing = true
        Task {
            let ready = await prepareForQuit()
            if !ready { finishing = false }
            sender.reply(toApplicationShouldTerminate: ready)
        }
        return .terminateLater
    }
}
