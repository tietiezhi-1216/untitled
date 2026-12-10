import SwiftUI

/// Self-sizing, non-Form card for viewing and recording a feature's global shortcuts.
/// Safe to embed inside any ScrollView without macOS grouped-Form height collapse.
package struct FeatureShortcutsCard: View {
    @EnvironmentObject private var store: AppStore
    @ViewState private var error: String?

    package let feature: FeatureID
    package let title: String
    package let defaultCommands: [AppCommand]
    package let footer: String?

    package init(
        feature: FeatureID,
        title: String = "全局快捷键",
        defaultCommands: [AppCommand],
        footer: String? = nil
    ) {
        self.feature = feature
        self.title = title
        self.defaultCommands = defaultCommands
        self.footer = footer
    }

    package var body: some View {
        let commands = store.commands(for: feature)
        let enabled = store.isEnabled(feature)

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                if !defaultCommands.isEmpty {
                    Button("恢复默认") {
                        restoreDefaults()
                    }
                    .controlSize(.small)
                    .disabled(!enabled)
                }
            }

            if !enabled {
                Text("当前模块已停用，启用后快捷键才会生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                    if index > 0 {
                        Divider().opacity(0.5)
                    }
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(store.title(for: command))
                                .font(.callout.weight(.medium))
                            if let help = store.presentation(for: command.action).bindingHelp, !help.isEmpty {
                                Text(help)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let message = store.hotKeyErrors[command.id] {
                                HStack(spacing: 8) {
                                    Text(message)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                    if store.shortcutRecoveryNeeded {
                                        Button(store.permissions.hasShortcutRoutingAccess() ? "重试" : "前往授权") {
                                            if store.permissions.hasShortcutRoutingAccess() {
                                                store.retryHotKeys()
                                            } else {
                                                store.permissions.revealShortcutRoutingPermissions()
                                            }
                                        }
                                        .controlSize(.mini)
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                        }

                        Spacer(minLength: 12)

                        ShortcutRecorder(
                            hotKey: Binding(
                                get: { command.hotKey },
                                set: { set($0, for: command) }
                            ),
                            error: $error,
                            allowedInputs: feature.allowedShortcutInputs
                        )
                        .frame(width: 176, height: 28)
                        .disabled(!enabled)
                        .accessibilityLabel("修改\(store.title(for: command))快捷键")

                        Button("清除") {
                            set(nil, for: command)
                        }
                        .controlSize(.small)
                        .disabled(!enabled || command.hotKey == nil)
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                }
            }
            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func set(_ key: HotKey?, for command: AppCommand) {
        var updated = command
        updated.hotKey = key
        updated.isEnabled = true
        do {
            try store.updateCommand(updated)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func restoreDefaults() {
        for cmd in store.commands(for: feature) {
            store.deleteCommand(cmd.id)
        }
        for cmd in defaultCommands {
            try? store.addCommand(cmd)
        }
        error = nil
    }
}
