import SwiftUI

package struct HostUpdateLogView: View {
    let entries: [HostUpdateLogEntry]
    let installedVersion: String
    @Environment(\.dismiss) private var dismiss

    package init(entries: [HostUpdateLogEntry] = HostUpdateLog.bundled, installedVersion: String) {
        self.entries = entries
        self.installedVersion = installedVersion
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("更新日志").font(.title2.weight(.semibold))
                    Text(entries.isEmpty ? "暂无更新记录" : "最近 \(entries.count) 次更新")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)
            Divider()
            if entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text("暂无更新日志").font(.callout).foregroundStyle(.secondary)
                    Text("新版本发布后会在这里记录更新内容。").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            entryView(entry)
                            if index < entries.count - 1 {
                                Divider().opacity(0.5)
                            }
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                }
            }
        }
        .frame(width: 520, height: 460)
        .accessibilityIdentifier("host.updateLog")
    }

    private func entryView(_ entry: HostUpdateLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("v\(entry.version)").font(.callout.weight(.semibold))
                Text("build \(entry.build)").font(.caption).foregroundStyle(.secondary)
                if entry.version == installedVersion {
                    Text("当前版本")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                Spacer(minLength: 8)
                Text(entry.date).font(.caption).foregroundStyle(.secondary)
            }
            Text(entry.title).font(.callout.weight(.medium))
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(entry.changes.enumerated()), id: \.offset) { _, change in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(change)
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("host.updateLog.\(entry.version)")
    }
}
