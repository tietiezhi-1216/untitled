import AppKit
import SwiftUI
import UntitledCore
import UntitledFeatureCapture
import UntitledFeatureProxy
import UntitledFeatureSharing
import UntitledFeatureSpeech

/// Option C: Compact Control-Center-style Menu Bar Popover.
struct MenuBarPopoverView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    let modules: AppModules
    @ObservedObject var softwareUpdate: HostSoftwareUpdate
    let onOpenDestination: (WorkspaceDestination) -> Void

    private let tileColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            quickToggleGrid
            quickActionsRow
            if softwareUpdate.hasUpdatePrompt {
                HostUpdatePrompt(update: softwareUpdate)
            }
            if store.shortcutRecoveryNeeded {
                shortcutRecoveryBanner
            }
            Divider().opacity(0.6)
            footer
        }
        .padding(16)
        .frame(width: 312)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "scribble")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text(HostInfo.name)
                .font(.system(size: 14, weight: .semibold))
            Text("v\(HostInfo.version)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.primary.opacity(0.06), in: Capsule())
            Spacer()
            Button {
                store.setHotKeysPaused(!store.hotKeysPaused)
            } label: {
                Image(systemName: store.hotKeysPaused ? "keyboard.badge.ellipsis" : "keyboard")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(store.hotKeysPaused ? Color.orange : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .help(store.hotKeysPaused ? "已暂停全局快捷键，点击恢复" : "暂停全局快捷键")
        }
    }

    private var quickToggleGrid: some View {
        LazyVGrid(columns: tileColumns, spacing: 10) {
            QuickControlTile(
                title: "网络代理",
                subtitle: store.isEnabled(.proxy) ? modules.proxy.statusSummary : "未启用",
                symbol: FeatureID.proxy.symbol,
                isActive: store.isEnabled(.proxy) && modules.proxy.isRunning
            ) {
                if !store.isEnabled(.proxy) { store.setEnabled(.proxy, true) }
                do { try modules.proxy.toggle(in: store) }
                catch { store.handleExecutionError(error) }
            }

            QuickControlTile(
                title: "外设共享",
                subtitle: store.isEnabled(.peripheralSharing) ? modules.sharing.statusSummary : "未启用",
                symbol: FeatureID.peripheralSharing.symbol,
                isActive: store.isEnabled(.peripheralSharing) && modules.sharing.isRunning
            ) {
                if !store.isEnabled(.peripheralSharing) { store.setEnabled(.peripheralSharing, true) }
                do { try modules.sharing.toggle(in: store) }
                catch { store.handleExecutionError(error) }
            }

            QuickControlTile(
                title: "语音听写",
                subtitle: store.isEnabled(.speech) ? modules.speech.statusSummary : "未启用",
                symbol: FeatureID.speech.symbol,
                isActive: store.isEnabled(.speech) && modules.speech.isBusy
            ) {
                if !store.isEnabled(.speech) { store.setEnabled(.speech, true) }
                do { try modules.speech.toggle(in: store) }
                catch { store.handleExecutionError(error) }
            }

            QuickControlTile(
                title: "无线麦",
                subtitle: store.isEnabled(.wirelessMic) ? modules.wirelessMic.statusSummary : "未启用",
                symbol: FeatureID.wirelessMic.symbol,
                isActive: store.isEnabled(.wirelessMic) && modules.wirelessMic.isRunning
            ) {
                if !store.isEnabled(.wirelessMic) { store.setEnabled(.wirelessMic, true) }
                do { try modules.wirelessMic.toggle(in: store) }
                catch { store.handleExecutionError(error) }
            }
        }
    }

    private var quickActionsRow: some View {
        let regionHotKey = store.commands(for: .screenshot)
            .first(where: { $0.action == .captureRegion && $0.isEnabled })?.hotKey?.display

        return HStack(spacing: 10) {
            Button {
                dismiss()
                if !store.isEnabled(.screenshot) { store.setEnabled(.screenshot, true) }
                Task {
                    do { try await modules.capture.perform(.captureRegion, in: store) }
                    catch { store.handleExecutionError(error) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 12, weight: .semibold))
                    Text("区域截图")
                        .font(.system(size: 12, weight: .medium))
                    if let regionHotKey {
                        Text(regionHotKey)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)

            Button {
                dismiss()
                if !store.isEnabled(.screenshot) { store.setEnabled(.screenshot, true) }
                Task {
                    do { try await modules.capture.perform(.captureRecording, in: store) }
                    catch { store.handleExecutionError(error) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: modules.capture.isRecording ? "stop.circle.fill" : "record.circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(modules.capture.isRecording ? Color.red : Color.primary)
                    Text(modules.capture.isRecording ? "停止录屏" : "开始录屏")
                        .font(.system(size: 12, weight: .medium))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private var shortcutRecoveryBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text("部分全局快捷键需要辅助功能授权")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button(store.permissions.hasShortcutRoutingAccess() ? "重试" : "授权") {
                if store.permissions.hasShortcutRoutingAccess() {
                    store.retryHotKeys()
                } else {
                    openMain(destination: .permissions)
                }
            }
            .controlSize(.mini)
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                openMain(destination: nil)
            } label: {
                Label("打开主窗口", systemImage: "macwindow")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)

            Spacer()

            Button {
                openMain(destination: .permissions)
            } label: {
                Image(systemName: "hand.raised")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("系统权限")

            Button {
                openMain(destination: .settings)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("设置")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("退出 \(HostInfo.name)")
        }
    }

    private func openMain(destination: WorkspaceDestination?) {
        dismiss()
        if let destination { onOpenDestination(destination) }
        openWindow(id: "main")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

private struct QuickControlTile: View {
    let title: String
    let subtitle: String
    let symbol: String
    let isActive: Bool
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isActive ? Color(nsColor: .windowBackgroundColor) : .primary)
                        .frame(width: 28, height: 28)
                        .background(
                            isActive ? Color.primary : Color.primary.opacity(0.08),
                            in: Circle()
                        )
                    Spacer()
                    Circle()
                        .fill(isActive ? Color.green : Color.primary.opacity(0.18))
                        .frame(width: 6, height: 6)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isActive ? Color.primary.opacity(0.11) : Color.primary.opacity(hovered ? 0.07 : 0.04))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isActive ? Color.primary.opacity(0.22) : Color.primary.opacity(0.08),
                        lineWidth: 0.75
                    )
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
