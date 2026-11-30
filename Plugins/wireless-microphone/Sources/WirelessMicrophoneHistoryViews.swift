import AppKit
import Charts
import SwiftUI
import UntitledPluginSDK
import UniformTypeIdentifiers

struct XiaomiUsageView: View {
    @ObservedObject var journal: WirelessMicrophoneJournal
    @ViewState private var scope = 7
    var body: some View {
        let usage = journal.usage(days: scope == 0 ? nil : scope)
        let buttons = XiaomiRemoteButton.allCases.sorted { (usage.keys[$0.rawValue] ?? 0) > (usage.keys[$1.rawValue] ?? 0) }
        VStack(alignment: .leading, spacing: 14) {
            Picker("统计范围", selection: $scope) { Text("今天").tag(1); Text("近七天").tag(7); Text("全部").tag(0) }.pickerStyle(.segmented)
            HStack(spacing: 28) {
                metric("按键次数", "\(usage.keys.values.reduce(0,+))")
                metric("语音次数", "\(usage.sessions)")
                metric("收音时长", String(format: "%.1f 秒", usage.seconds))
            }
            GroupBox("按键排行") {
                if usage.keys.isEmpty {
                    Text("尚无按键记录。接通语音或启用按键映射后，实体按键会计入这里。")
                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                } else {
                    Chart(buttons.filter { usage.keys[$0.rawValue] != nil }) { button in
                        BarMark(x: .value("次数", usage.keys[button.rawValue] ?? 0), y: .value("遥控器按键", button.title))
                    }.frame(height: CGFloat(max(70, usage.keys.count * 26))).padding(6)
                }
            }
            XiaomiUsageCalendar(journal: journal)
            if let actions = usage.actions, !actions.isEmpty {
                GroupBox("动作排行") {
                    VStack(alignment: .leading) {
                        ForEach(actions.keys.sorted { actions[$0, default: 0] > actions[$1, default: 0] }, id: \.self) { key in
                            HStack { Text(XiaomiButtonAction(rawValue: key)?.title ?? "其他"); Spacer(); Text("\(actions[key, default: 0])") }
                        }
                    }.padding(6)
                }
            }
            GroupBox("最长单次语音") {
                VStack(alignment: .leading, spacing: 5) {
                    if usage.longest.isEmpty { Text("收到第一段语音后显示时长。").foregroundStyle(.secondary) }
                    ForEach(Array(usage.longest.enumerated()), id: \.offset) { i, duration in
                        Text("\(i + 1)　\(duration, specifier: "%.2f") 秒").monospacedDigit()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
            if let issue = journal.issue { Text(issue).foregroundStyle(.orange) }
        }
    }
    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading) { Text(name).font(.caption).foregroundStyle(.secondary); Text(value).font(.title2.bold()).monospacedDigit() }
    }
}

struct XiaomiHistoryView: View {
    @ObservedObject var journal: WirelessMicrophoneJournal
    @ObservedObject var clients: WirelessMicrophoneAgentAccess
    @ObservedObject var recordings: WirelessMicrophoneRecordings
    let controls: XiaomiRemoteControls
    let report: (Error) -> Void
    @ViewState private var search = ""
    @ViewState private var app: String?
    @ViewState private var client = ""
    @ViewState private var status: String?
    @ViewState private var erase = false
    @ViewState private var recentDays = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("回眸") {
                VStack(alignment: .leading, spacing: 9) {
                    Toggle("记录通过无线麦听写的定稿", isOn: .init(get: { journal.keepsHistory }, set: { enable in
                        attempt { if enable { try controls.require(.accessibility) }; try journal.setRecording(enable) }
                    }))
                    Text("记录保存在本机。目标应用需通过辅助功能提供本次插入范围，密码框和无法确认的结果会跳过。").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("搜索定稿", text: $search)
                        Picker("应用", selection: $app) {
                            Text("全部应用").tag(String?.none)
                            ForEach(Set(journal.history.map(\.application)).sorted(), id: \.self) { Text($0).tag(Optional($0)) }
                        }.fixedSize()
                        Picker("日期", selection: $recentDays) { Text("全部").tag(0); Text("今天").tag(1); Text("近七天").tag(7) }.fixedSize()
                    }
                    if visible.isEmpty { Text("没有符合条件的定稿。").foregroundStyle(.secondary) }
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(visible) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.application).bold()
                                    Text(item.date.formatted(date: .abbreviated, time: .shortened))
                                    Spacer()
                                    Button("复制") { copy(item.text) }
                                    Button("删除") { attempt { try journal.delete([item.id]) } }
                                }.font(.caption)
                                Text(item.text).textSelection(.enabled)
                                Divider()
                            }
                        }
                    }
                    if !journal.history.isEmpty { Button("清空回眸…", role: .destructive) { erase = true } }
                    if let issue = journal.issue { Text(issue).foregroundStyle(.orange) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("本机录音") {
                VStack(alignment: .leading, spacing: 7) {
                    Toggle("另存语音为本机录音", isOn: .init(get: { recordings.enabled }, set: { value in attempt { try recordings.setEnabled(value) } }))
                    ForEach(recordings.items) { item in
                        HStack {
                            Text(item.date.formatted(date: .abbreviated, time: .shortened))
                            Text("\(item.seconds, specifier: "%.1f") 秒").monospacedDigit()
                            Spacer()
                            Button(recordings.playing == item.url ? "停止" : "播放") {
                                if recordings.playing == item.url { recordings.stopPlayback() } else { attempt { try recordings.play(item) } }
                            }
                            Button("导出…") {
                                let panel = NSSavePanel()
                                panel.allowedContentTypes = [.wav]
                                panel.nameFieldStringValue = "无线麦录音.wav"
                                if panel.runModal() == .OK, let to = panel.url {
                                    attempt { try Data(contentsOf: item.url, options: .mappedIfSafe).write(to: to, options: .atomic) }
                                }
                            }
                            Button("删除") { attempt { try recordings.delete(item) } }
                        }
                    }
                    if let message = recordings.issue { Text(message).foregroundStyle(.orange) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("本地 Agent 只读访问") {
                VStack(alignment: .leading, spacing: 7) {
                    Text("为每个客户端单独授权。客户端可读取本机定稿，并可能把读取的内容发送给它的模型。").font(.callout)
                    HStack { TextField("客户端名称", text: $client); Button("创建授权") { attempt { try clients.create(client); client = "" } }.disabled(client.isEmpty) }
                    ForEach(clients.clients) { item in
                        HStack { Text(item.name); Spacer()
                            Menu("复制连接配置") {
                                Button("JSON") { attempt { copy(try clients.configuration(item, toml: false)); status = "含密钥的 JSON 配置已复制。" } }
                                Button("TOML") { attempt { copy(try clients.configuration(item, toml: true)); status = "含密钥的 TOML 配置已复制。" } }
                            }
                            Button("撤销") { attempt { try clients.revoke(item.id); status = "授权已撤销。" } }
                        }
                    }
                    if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
        }.confirmationDialog("清空本机保存的全部无线麦定稿？", isPresented: $erase) {
            Button("清空回眸", role: .destructive) { attempt { try journal.delete(Set(journal.history.map(\.id))) } }
        }
    }

    private var visible: [XiaomiUtterance] {
        let start = Calendar.current.startOfDay(for: .now)
        let since = recentDays == 0 ? nil : Calendar.current.date(byAdding: .day, value: 1 - recentDays, to: start)
        return journal.history.filter { row in
            (app == nil || row.application == app) && (search.isEmpty || row.text.localizedCaseInsensitiveContains(search)) &&
                (since.map { row.date >= $0 } ?? true)
        }
    }
    private func copy(_ value: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
    private func attempt(_ work: () throws -> Void) { do { try work() } catch { report(error) } }
}
