import AppKit

@MainActor
package enum ActionExecutor {
    package static let actions: Set<ActionKind> = Set(ActionKind.hostPresentation.keys)

    package static func execute(_ command: AppCommand, showMainWindow: () -> Void) async throws {
        try command.action.validateTarget(command.target)
        switch command.action {
        case .openApplication:
            try await withApplicationURL(for: command) { url in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            }
        case .openURL:
            guard let url = URL(string: command.target), NSWorkspace.shared.open(url) else {
                throw PluginError.invalid("无法打开网址。")
            }
        case .runShortcut:
            var components = URLComponents()
            components.scheme = "shortcuts"
            components.host = "run-shortcut"
            components.queryItems = [URLQueryItem(name: "name", value: command.target)]
            guard let url = components.url, NSWorkspace.shared.open(url) else {
                throw PluginError.invalid("无法打开「快捷指令」，请确认已安装并存在同名指令。")
            }
        case .showMainWindow:
            showMainWindow()
        default:
            throw PluginError.invalid("未提供此操作：\(command.action.rawValue)")
        }
    }

    package static func applicationBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    package static func withApplicationURL(for command: AppCommand, _ operation: (URL) async throws -> Void) async throws {
        try command.action.validateTarget(command.target)
        var stale = false
        var bookmarkIsDir: ObjCBool = false
        if let bookmark = command.applicationBookmark,
           let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
           url.pathExtension.lowercased() == "app",
           FileManager.default.fileExists(atPath: url.path, isDirectory: &bookmarkIsDir), bookmarkIsDir.boolValue {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try await operation(url)
            return
        }
        let url = URL(fileURLWithPath: command.target)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw PluginError.invalid("找不到应用程序：\(url.lastPathComponent)")
        }
        try await operation(url)
    }
}
