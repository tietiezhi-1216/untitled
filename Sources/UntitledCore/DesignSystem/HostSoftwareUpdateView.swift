import SwiftUI

package struct HostSoftwareUpdateView: View {
    @ObservedObject var update: HostSoftwareUpdate
    @ViewState private var showingNotes = false
    @ViewState private var showingLog = false

    package init(update: HostSoftwareUpdate) { self.update = update }

    package var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.down.app")
                .font(.system(size: 36, weight: .light)).foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(spacing: 5) {
                Text(HostInfo.name).font(.title2.weight(.semibold))
                Text("版本 \(update.installed.display)").font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("host.update.currentVersion")
            }
            if !summary.isEmpty {
                Text(summary).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(3)
                    .accessibilityIdentifier("host.update.status")
            }
            if let reason = update.installUnavailableReason, let release,
               release.installPackage(for: update.installed) != nil {
                Text(reason).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(2)
                    .accessibilityIdentifier("host.update.installUnavailable")
            }
            HStack(spacing: 12) {
                if update.isChecking {
                    ProgressView().controlSize(.small)
                    Button("取消") { update.cancel() }.disabled(update.isCancelling)
                } else if update.isPreparingUpdate {
                    if let fraction = update.installFraction {
                        ProgressView(value: fraction).frame(width: 220)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Button("取消") { update.cancelInstall() }.disabled(update.isCancellingInstall)
                        .accessibilityIdentifier("host.update.cancelInstall")
                } else if update.isInstallingUpdate {
                    ProgressView().controlSize(.small)
                    Button("正在重启…") {}.disabled(true)
                        .accessibilityIdentifier("host.update.installing")
                } else if let page = release?.downloadPage(for: update.installed) {
                    if update.canInstallAutomatically, release?.installPackage(for: update.installed) != nil {
                        Button(update.isUpdatePrepared ? "安装并重启"
                               : (update.installError == nil ? "下载并更新" : "重试更新")) {
                            update.installUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(update.isChecking)
                        .accessibilityIdentifier("host.update.install")
                        if update.installError != nil {
                            Link("前往下载", destination: page)
                                .accessibilityIdentifier("host.update.downloadPage")
                        }
                    } else {
                        Link("前往下载", destination: page).buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("host.update.downloadPage")
                    }
                    Button("重新检查") { update.check() }
                        .accessibilityIdentifier("host.update.check")
                } else {
                    Button("检查更新") { update.check() }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("host.update.check")
                }
            }
            if let release, release.compare(to: update.installed) == .newer, !release.notes.isEmpty {
                DisclosureGroup("更新说明", isExpanded: $showingNotes) {
                    ScrollView {
                        Text(verbatim: release.notes).font(.callout).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    }
                    .frame(maxHeight: 110)
                }
                .font(.callout)
                .frame(maxWidth: 480)
            }
            Spacer(minLength: 0)
            HStack(spacing: 16) {
                Button("更新日志") { showingLog = true }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("host.update.log")
                Link("发布记录", destination: HostInfo.repository.appendingPathComponent("releases"))
                    .accessibilityIdentifier("host.update.releases")
            }
            .font(.caption)
        }
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("host.softwareUpdate")
        .sheet(isPresented: $showingLog) {
            HostUpdateLogView(installedVersion: update.installed.version)
        }
        .onChange(of: update.report) { _, _ in showingNotes = false }
        .onDisappear { showingNotes = false; showingLog = false }
    }

    private var release: HostSoftwareRelease? {
        guard !update.isChecking, let report = update.report,
              case .release(let release) = report else { return nil }
        if update.message != nil && !update.isUpdatePrepared { return nil }
        return release
    }
    private var summary: String {
        if update.isChecking { return update.isCancelling ? "正在取消…" : "正在检查更新…" }
        if let status = update.installStatus { return status }
        if let error = update.installError { return error }
        if let version = update.preparedVersion { return "新版本 \(version) 已下载并验证，可安装并重启。" }
        if let message = update.message { return message }
        guard let report = update.report else { return "" }
        switch report {
        case .unpublished: return "暂无可读取的发布版本。"
        case .release(let release):
            switch release.compare(to: update.installed) {
            case .newer:
                return release.hasCompatibleArchive ? "新版本 \(release.version) 可用。" : "版本 \(release.version) 暂无适合此 Mac 的安装包。"
            case .current: return "已是最新版本。"
            case .ahead: return "当前版本较新，无需更新。"
            case .unknown: return "无法比较版本，请查看发布记录。"
            }
        }
    }
}
