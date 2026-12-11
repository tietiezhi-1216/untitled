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
    @ViewState private var selection: WorkspaceDestination = .feature(.screenshot)
    private let modules: AppModules

    init() {
        let modules = AppModules()
        self.modules = modules
        let isolatedDirectory = AppModules.isolatedDirectoryForLaunch()
        _store = StateObject(wrappedValue: AppModules.makeStore(modules: modules, directory: isolatedDirectory))
    }

    var body: some Scene {
        Window(HostInfo.name, id: "main") {
            MainWindowView(selection: $selection, modules: modules)
                .environmentObject(store)
                .onAppear { [store, appDelegate] in
                    appDelegate.prepareForQuit = { [weak store] in await store?.prepareForQuit() ?? true }
                    appDelegate.showMainWindow = { [weak store] in store?.showMainWindow() }
                    guard !appDelegate.handledLaunchArguments else { return }
                    appDelegate.handledLaunchArguments = true
                    let arguments = ProcessInfo.processInfo.arguments
                    Task { await store.launch(arguments: arguments) }
                }
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.automatic)
        .defaultSize(width: 920, height: 640)
        .onChange(of: appearance, initial: true) { _, appearance in
            NSApplication.shared.appearance = appearance.appKitAppearance
        }

        Settings {
            SettingsWorkspaceView(permissions: store.permissions)
                .environmentObject(store)
                .frame(width: 580, height: 500)
        }

        MenuBarExtra(HostInfo.name, systemImage: "scribble") {
            MenuBarPopoverView(modules: modules) { destination in
                selection = destination
            }
            .environmentObject(store)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor final class UntitledAppDelegate: NSObject, NSApplicationDelegate {
    var prepareForQuit: (() async -> Bool)?
    var showMainWindow: (() -> Void)?
    var handledLaunchArguments = false
    private var finishing = false

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let showMainWindow else { return true }
        showMainWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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
