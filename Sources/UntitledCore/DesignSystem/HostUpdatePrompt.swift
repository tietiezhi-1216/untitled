import SwiftUI

/// Compact update banner shared by the main window and menu bar popover.
/// It surfaces background check/download progress and offers one click install
/// once preparations are complete.
package struct HostUpdatePrompt: View {
    @ObservedObject var update: HostSoftwareUpdate
    @Environment(\.openURL) private var openURL

    package init(update: HostSoftwareUpdate) { self.update = update }

    package var body: some View {
        if let release = update.availableRelease {
            content(for: release)
        } else if let version = update.preparedVersion {
            actionBar(symbol: "arrow.down.circle.fill", text: "新版本 \(version) 已就绪",
                      buttonTitle: "安装并重启", disabled: update.isChecking) {
                update.installUpdate()
            }
        } else if update.isInstallingUpdate {
            progressBar(text: update.installStatus ?? "正在安装并重启…")
        } else if update.isPreparingUpdate {
            progressBar(text: update.installStatus ?? "正在准备更新…")
        }
    }

    @ViewBuilder
    private func content(for release: HostSoftwareRelease) -> some View {
        if update.isInstallingUpdate {
            progressBar(text: update.installStatus ?? "正在安装并重启…")
        } else if update.isPreparingUpdate {
            progressBar(text: update.installStatus ?? "正在准备更新…")
        } else if update.installError != nil {
            if update.canInstallAutomatically, release.installPackage(for: update.installed) != nil {
                actionBar(symbol: "exclamationmark.triangle.fill", text: "更新 \(release.version) 未完成",
                          buttonTitle: "重试更新", disabled: update.isChecking) {
                    update.installUpdate()
                }
            } else if release.hasCompatibleArchive {
                actionBar(symbol: "exclamationmark.triangle.fill", text: "新版本 \(release.version) 可用",
                          buttonTitle: "前往下载", disabled: false) {
                    openURL(release.pageURL)
                }
            }
        } else if let version = update.preparedVersion {
            actionBar(symbol: "arrow.down.circle.fill", text: "新版本 \(version) 已就绪",
                      buttonTitle: "安装并重启", disabled: update.isChecking) {
                update.installUpdate()
            }
        } else if release.hasCompatibleArchive {
            if update.canInstallAutomatically, release.installPackage(for: update.installed) != nil {
                actionBar(symbol: "arrow.down.circle", text: "新版本 \(release.version) 可用",
                          buttonTitle: "下载并更新", disabled: update.isChecking) {
                    update.installUpdate()
                }
            } else {
                actionBar(symbol: "arrow.down.circle", text: "新版本 \(release.version) 可用",
                          buttonTitle: "前往下载", disabled: false) {
                    openURL(release.pageURL)
                }
            }
        }
    }

    private func progressBar(text: String) -> some View {
        bar {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
        .accessibilityIdentifier("host.updatePrompt")
    }

    private func actionBar(symbol: String, text: String, buttonTitle: String,
                           disabled: Bool, action: @escaping () -> Void) -> some View {
        bar {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text(text)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
            Spacer(minLength: 8)
            Button(buttonTitle, action: action)
                .buttonStyle(.borderedProminent)
                .disabled(disabled)
                .fixedSize()
                .accessibilityIdentifier("host.updatePrompt.action")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("host.updatePrompt")
    }

    private func bar<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.10), radius: 8, y: 3)
    }
}
