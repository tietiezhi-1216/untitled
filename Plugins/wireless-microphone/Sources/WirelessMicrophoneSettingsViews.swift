import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UntitledPluginSDK

struct XiaomiProfilesView: View {
    @ObservedObject var controls: XiaomiRemoteControls
    let report: (Error) -> Void
    @ViewState private var name = ""
    @ViewState private var removal: UUID?
    @ViewState private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("按键方案") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("编辑与手动使用", selection: Binding(get: { controls.preferences.selectedProfile }, set: { value in
                        change { $0.selectedProfile = value }
                    })) {
                        Text("默认方案").tag(UUID?.none)
                        ForEach(controls.preferences.profiles ?? []) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Toggle("根据前台应用自动切换方案", isOn: .init(get: { controls.preferences.automaticProfiles == true },
                                                                    set: { value in change { $0.automaticProfiles = value } }))
                    if let profile = (controls.preferences.profiles ?? []).first(where: { $0.id == controls.preferences.selectedProfile }) {
                        ForEach(profile.applications, id: \.self) { app in
                            HStack {
                                Text(app)
                                Spacer()
                                Button("移除匹配") { edit(profile.id) { $0.applications.removeAll { $0 == app } } }
                            }
                        }
                        HStack {
                            Button("添加匹配应用…") {
                                guard let app = xiaomiSelectApplication() else { return }
                                change { prefs in
                                    guard var list = prefs.profiles else { return }
                                    for i in list.indices {
                                        list[i].applications.removeAll { $0 == app }
                                        if list[i].id == profile.id { list[i].applications.append(app) }
                                    }
                                    prefs.profiles = list
                                }
                            }
                            Button("删除此方案", role: .destructive) { removal = profile.id }
                        }
                    }
                    HStack {
                        TextField("新方案名称", text: $name)
                        Button("复制当前方案") {
                            let old = controls.preferences
                            let active = old.profiles?.first { $0.id == old.selectedProfile }?.buttons ?? old.buttons
                            let profile = XiaomiMappingProfile(name: name.trimmingCharacters(in: .whitespacesAndNewlines), buttons: active)
                            change { $0.profiles = ($0.profiles ?? []) + [profile]; $0.selectedProfile = profile.id }
                            name = ""
                        }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("按键手势时间") {
                VStack(alignment: .leading) {
                    Toggle("执行按键动作时显示浮层反馈", isOn: .init(get: { controls.preferences.showFeedback == true },
                            set: { value in change { $0.showFeedback = value } }))
                    Stepper("双击间隔　\(controls.preferences.doubleTapMilliseconds ?? 300) 毫秒",
                            value: .init(get: { controls.preferences.doubleTapMilliseconds ?? 300 }, set: { v in change { $0.doubleTapMilliseconds = v } }), in: 150...600, step: 25)
                    Stepper("长按判定　\(controls.preferences.longPressMilliseconds ?? 550) 毫秒",
                            value: .init(get: { controls.preferences.longPressMilliseconds ?? 550 }, set: { v in change { $0.longPressMilliseconds = v } }), in: 300...1500, step: 50)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("动作库") {
                VStack(alignment: .leading, spacing: 6) {
                    if (controls.preferences.library ?? []).isEmpty { Text("在按键编辑器里可把常用语、组合动作或快捷键存入动作库。").foregroundStyle(.secondary) }
                    ForEach(controls.preferences.library ?? []) { item in
                        HStack {
                            Text(item.name).bold()
                            Text(item.binding.summary).foregroundStyle(.secondary)
                            Spacer()
                            Button("移除") { change { $0.library?.removeAll { $0.id == item.id } } }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("配置备份") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button("导出配置…") { transfer(exporting: true) }
                        Button("导入配置…") { transfer(exporting: false) }
                    }
                    if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
        }
        .confirmationDialog("删除所选按键方案？", isPresented: .init(get: { removal != nil }, set: { if !$0 { removal = nil } })) {
            Button("删除方案", role: .destructive) {
                guard let id = removal else { return }
                change { $0.profiles?.removeAll { $0.id == id }; $0.selectedProfile = nil }
                removal = nil
            }
        }
    }

    private func change(_ mutation: (inout XiaomiRemotePreferences) -> Void) {
        do { try controls.change(mutation) } catch { report(error) }
    }

    private func edit(_ id: UUID, _ mutation: (inout XiaomiMappingProfile) -> Void) {
        change { prefs in
            guard var list = prefs.profiles, let i = list.firstIndex(where: { $0.id == id }) else { return }
            mutation(&list[i])
            prefs.profiles = list
        }
    }

    private struct Backup: Codable { let format: String; let version: Int; let settings: XiaomiRemotePreferences }

    private func transfer(exporting: Bool) {
        do {
            if exporting {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = "无线麦配置.json"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                var portable = controls.preferences
                portable.mappingEnabled = false
                portable.voiceKeyMonitoring = nil
                portable.rememberedDevices = nil
                portable.microphoneUID = nil
                portable.outputUID = nil
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
                try encoder.encode(Backup(format: "untitled.wireless-microphone", version: 1, settings: portable)).write(to: url, options: .atomic)
                status = "配置已导出。"
            } else {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 524_288 else { throw PluginError.invalid("配置文件过大。") }
                let backup = try JSONDecoder().decode(Backup.self, from: Data(contentsOf: url))
                guard backup.format == "untitled.wireless-microphone", backup.version == 1 else { throw PluginError.invalid("无线麦配置格式不受支持。") }
                var settings = backup.settings
                settings.outputUID = controls.preferences.outputUID
                settings.microphoneUID = controls.preferences.microphoneUID
                try controls.importSettings(settings)
                status = "配置已导入。"
            }
        } catch { report(error) }
    }
}

struct XiaomiApplicationRulesView: View {
    @ObservedObject var controls: XiaomiRemoteControls
    let report: (Error) -> Void
    @ViewState private var learn: Task<Void, Never>?
    @ViewState private var countdown = 0
    var body: some View {
        GroupBox("聚焦与翻页") {
            VStack(alignment: .leading, spacing: 10) {
                Text("点记录后切到目标应用。记录输入框时点选该输入框，记录翻页区域时把鼠标放在需要滚动的位置。").font(.callout)
                HStack {
                    Button("记录输入框") { record(focus: true) }
                    Button("记录翻页区域") { record(focus: false) }
                }.disabled(countdown > 0)
                if countdown > 0 {
                    HStack { Text("\(countdown) 秒后记录").monospacedDigit(); Button("取消") { cancel() } }
                }
                ForEach((controls.preferences.applicationRules ?? [:]).keys.sorted(), id: \.self) { id in
                    let rule = controls.preferences.applicationRules?[id]
                    HStack {
                        Text(id)
                        if rule?.focusRole != nil { Image(systemName: "text.cursor").help("已记录输入框") }
                        if rule?.scrollX != nil { Image(systemName: "scroll").help("已记录翻页区域") }
                        Spacer()
                        Button("移除") { do { try controls.change { $0.applicationRules?[id] = nil } } catch { report(error) } }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }.onDisappear { cancel() }
    }
    private func cancel() { learn?.cancel(); learn = nil; countdown = 0 }
    private func record(focus: Bool) {
        do { try controls.require(.accessibility) } catch { report(error); return }
        cancel()
        countdown = 3
        learn = Task { @MainActor in
            do {
                while countdown > 0 { try await Task.sleep(for: .seconds(1)); countdown -= 1 }
                guard controls.authorized(.accessibility) else { return }
                let previous = XiaomiApplicationAccess.front?.bundleIdentifier.flatMap { controls.preferences.applicationRules?[$0] }
                let (id, rule) = try XiaomiApplicationAccess.learnedRule(focus: focus, existing: previous)
                try controls.change { var rules = $0.applicationRules ?? [:]; rules[id] = rule; $0.applicationRules = rules }
            } catch is CancellationError {} catch { report(error) }
        }
    }
}
