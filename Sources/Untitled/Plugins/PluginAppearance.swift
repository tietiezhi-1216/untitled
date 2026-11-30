import AppKit
import UntitledPluginSDK
import SwiftUI

package struct PluginPresentation: Codable, Equatable, Sendable, Identifiable {
    package let id: String
    package let repository: URL
    package let version: String
    package let name: String
    package var displayName: String? = nil
    package let summary: String
    package let icon: PluginIcon?
    package var readmeURL: URL? = nil
}

// The catalog can name a symbol introduced after the user's version of macOS.
func availablePluginSymbol(_ name: String?) -> String? {
    guard let name, NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil else { return nil }
    return name
}

/// Bundled display metadata refreshes older installed plugin names and icons.
/// Actions, versions, enabled state and user configuration always come from the installed package.
package struct PluginPresentationIndex: Sendable {
    package let plugins: [PluginPresentation]

    package static let bundled: Self = {
        let url: URL?
        if let resource = Bundle.main.url(forResource: "BundledPlugins", withExtension: "json") { url = resource }
        else {
            #if SWIFT_PACKAGE
            url = Bundle.module.url(forResource: "BundledPlugins", withExtension: "json")
            #else
            url = nil
            #endif
        }
        guard let url, let data = try? Data(contentsOf: url), data.count <= 1024 * 1024,
              let plugins = try? JSONDecoder().decode([PluginPresentation].self, from: data),
              plugins.allSatisfy({ $0.icon == nil || (try? $0.icon?.validate()) != nil }) else { return Self(plugins: []) }
        return Self(plugins: plugins)
    }()

    package func displayName(id: String, repository: URL) -> String? {
        plugins.first { $0.id == id && $0.repository == repository }?.displayName
    }

    package func appearance(id: String, repository: URL, version: String) -> PluginPresentation? {
        plugins.first { candidate in
            candidate.id == id && candidate.repository == repository &&
                Version(version).map { current in Version(candidate.version).map { current <= $0 } ?? false } == true
        }
    }
}

struct PluginIconView: View {
    var icon: PluginIcon?
    var fallbackSymbol = "puzzlepiece.extension"
    var size: CGFloat = 48

    var body: some View {
        Image(systemName: availablePluginSymbol(icon?.symbol) ?? availablePluginSymbol(fallbackSymbol) ?? "puzzlepiece.extension")
            .symbolRenderingMode(.monochrome)
            .font(.system(size: size * 0.52, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background((icon?.color ?? .accentColor).opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.24))
            .accessibilityHidden(true)
    }
}
