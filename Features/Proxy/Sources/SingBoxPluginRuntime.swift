import Combine
import Foundation
import SwiftUI
import UntitledCore

extension ActionKind {
    static let singBoxToggle = Self(rawValue: "singbox.toggle")
}

@MainActor final class SingBoxController: ObservableObject {
    enum Phase { case off, starting, running, stopping }
    @Published private(set) var phase: Phase = .off
    @Published private(set) var recoveryPending = false
    @Published var message: String?
    @Published private(set) var lanInterfaces: [SingBoxLANInterface] = []
    @Published private(set) var lanInterface: SingBoxLANInterface?
    @Published private(set) var activeLAN: SingBoxLANSession?
    private var lanObserver: SingBoxLANObserver?
    enum NodeDelay { case milliseconds(Int), unavailable }
    @Published private(set) var nodeDelays: [String: NodeDelay] = [:]
    @Published private(set) var probingNode: String?
    @Published private(set) var switchingNode = false
    @Published private(set) var nodeMessage: String?
    private var nodeProfile: UUID?
    private var nodeAPI: SingBoxNodeAPI?
    private var nodeProbe: Task<Void, Never>?
    private var nodeChange: Task<Void, Never>?
    private var liveChoices: [String: String] = [:]
    private let library: SingBoxProfiles
    private let kernel = SingBoxKernel()
    private let proxy: PluginSystemProxyClient
    private let preferencesDirectory: URL
    private let isAllowed: () -> Bool
    private let requireSystemProxy: () throws -> Void
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    var profiles: [SingBoxProfile] { library.profiles }
    var selected: UUID? { library.selected }
    var useSystemProxy: Bool { library.useSystemProxy }
    var busy: Bool { phase == .starting || phase == .stopping }

    init(library: SingBoxProfiles, proxy: PluginSystemProxyClient, directory: URL,
         isAllowed: @escaping () -> Bool, requireSystemProxy: @escaping () throws -> Void) {
        self.library = library; self.proxy = proxy; preferencesDirectory = directory
        self.isAllowed = isAllowed; self.requireSystemProxy = requireSystemProxy
        recoveryPending = proxy.isPending()
        kernel.didExit = { [weak self] in self?.coreExited() }
    }

    func add(name: String, configuration: String) throws {
        try library.add(name: name, configuration: configuration)
        objectWillChange.send()
    }
    func rename(_ id: UUID, name: String) throws {
        try library.rename(id, name: name)
        objectWillChange.send()
    }
    func delete(_ id: UUID) throws {
        if id == selected, phase != .off { try stop() }
        try library.delete(id)
        objectWillChange.send()
    }
    func select(_ id: UUID) throws {
        guard selected != id, !busy else { return }
        if phase == .running {
            let prepared = try library.configuration(for: id)
            try library.select(id)
            launch(prepared, profile: id, replacing: true, lan: activeLAN)
        } else {
            try library.select(id)
        }
        objectWillChange.send()
    }
    func setUseSystemProxy(_ use: Bool) {
        guard phase == .off else { return }
        report { try library.setUseSystemProxy(use); objectWillChange.send() }
    }
    func setLANSharing(_ enabled: Bool) {
        guard phase == .off else { return }
        if !enabled { clearLAN(); return }
        report {
            let interfaces = SingBoxLANInterface.current()
            guard let first = interfaces.first else {
                throw PluginError.invalid("没有可共享的私有 IPv4 网卡。请先连上可信的 Wi-Fi 或有线网络。")
            }
            lanInterfaces = interfaces
            lanInterface = first
        }
    }

    func selectLANInterface(_ interface: SingBoxLANInterface?) {
        guard phase == .off, let interface, lanInterfaces.contains(interface) else { return }
        lanInterface = interface
    }

    func toggle() throws {
        switch phase {
        case .off:
            guard isAllowed() else { throw PluginError.invalid("请先启用「代理」插件。") }
            if recoveryPending { try restore() }
            guard let selected else { throw PluginError.invalid("请先粘贴并保存一套配置。") }
            if useSystemProxy { try requireSystemProxy() }
            guard SingBoxKernel.installedExecutable != nil else {
                throw PluginError.invalid("没有找到 sing-box。请在终端执行 brew install sing-box，安装后重试。")
            }
            let lan = try lanInterface.map { try SingBoxLANSession(interface: $0) }
            launch(try library.configuration(for: selected), profile: selected, replacing: false, lan: lan)
        case .starting: try stop()
        case .running: stopInteractively()
        case .stopping: break
        }
    }

    private func launch(_ configuration: Data, profile: UUID, replacing: Bool, lan: SingBoxLANSession?) {
        resetNodes()
        lanObserver = nil
        activeLAN = nil
        let token = UUID()
        generation = token
        phase = .starting
        message = nil
        operation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == token { self.operation = nil } }
            do {
                if replacing {
                    // Keep the system pointed at the same loopback endpoint; do not temporarily route apps directly.
                    kernel.stop()
                    guard await kernel.waitForStop() else { throw PluginError.invalid("旧内核尚未停止，请重试。") }
                }
                try Task.checkCancellation()
                guard let executable = SingBoxKernel.installedExecutable, isAllowed() else {
                    throw PluginError.invalid("插件已停用或找不到 sing-box 内核。")
                }
                if let lan {
                    try validateLAN(lan)
                    lanObserver = try SingBoxLANObserver(device: lan.interface.device) { [weak self] in
                        Task { @MainActor in self?.lanDidChange(token) }
                    }
                }
                let plan = try SingBoxNodePlan(configuration: configuration, choices: library.nodeChoices(for: profile))
                let endpoint = try plan.groups.isEmpty ? nil : SingBoxKernel.nodeEndpoint()
                try await kernel.start(configuration: plan.encoded(for: endpoint, lan: lan), executable: executable,
                                       directory: preferencesDirectory, controller: endpoint, lan: lan?.interface)
                try Task.checkCancellation()
                guard isAllowed() else { throw PluginError.invalid("插件已停用。") }
                if let lan { try validateLAN(lan) }
                if useSystemProxy && !replacing { try proxy.apply(SingBoxConfiguration.port) }
                activeLAN = lan
                nodeAPI = endpoint.map(SingBoxNodeAPI.init)
                nodeProfile = profile
                recoveryPending = proxy.isPending()
                phase = .running
            } catch {
                guard generation == token else { return }
                clearLAN()
                var failure = error.localizedDescription
                do { try restore() }
                catch { failure += "\n原系统代理尚未恢复：\(error.localizedDescription)" }
                kernel.stop()
                phase = .stopping
                if !(await kernel.waitForStop()), !Task.isCancelled { failure += "\n内核没有在预期时间内退出。" }
                guard generation == token else { return }
                phase = .off
                message = failure
            }
        }
    }

    private func validateLAN(_ session: SingBoxLANSession) throws {
        guard SingBoxLANInterface.current().contains(session.interface) else {
            throw PluginError.invalid("所选局域网地址已改变。请重新选择可信网络后开启共享。")
        }
    }

    private func lanDidChange(_ token: UUID) {
        guard generation == token, lanObserver != nil else { return }
        let notice = "所选网卡的局域网设置发生变化。共享已取消，请检查网络后再开启代理。"
        do { try stop(); message = notice }
        catch { message = "\(notice)\n原系统代理尚未恢复：\(error.localizedDescription)" }
    }

    private func clearLAN() {
        guard lanInterface != nil || activeLAN != nil || lanObserver != nil else { return }
        lanObserver = nil
        activeLAN = nil
        lanInterface = nil
        lanInterfaces = []
    }

    func nodeGroups(for profile: UUID) throws -> [SingBoxNodeGroup] {
        try SingBoxNodePlan(configuration: library.configuration(for: profile), choices: library.nodeChoices(for: profile)).groups
    }

    func chosenNode(for group: SingBoxNodeGroup, profile: UUID) -> String {
        if profile == nodeProfile, let selected = liveChoices[group.id] { return selected }
        return library.nodeChoices(for: profile)[group.id].flatMap { group.tags.contains($0) ? $0 : nil } ?? group.initial
    }

    func canProbe(profile: UUID) -> Bool { phase == .running && nodeProfile == profile && nodeAPI != nil }

    func chooseNode(_ tag: String, group: SingBoxNodeGroup, profile: UUID) throws {
        guard !busy, group.selectable, group.tags.contains(tag), !switchingNode,
              tag != chosenNode(for: group, profile: profile) else { return }
        if profile == nodeProfile, let api = nodeAPI {
            switchingNode = true
            nodeMessage = nil
            nodeChange = Task { [weak self] in
                do {
                    try await api.select(group: group.id, tag: tag)
                    guard let self, !Task.isCancelled else { return }
                    liveChoices[group.id] = tag
                    do { try library.saveNode(tag, group: group.id, for: profile) }
                    catch { nodeMessage = "已切换节点，但未能保存选择。" }
                    switchingNode = false
                    nodeChange = nil
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    nodeMessage = "无法切换节点，请检查配置后重试。"
                    switchingNode = false
                    nodeChange = nil
                }
            }
        } else {
            try library.saveNode(tag, group: group.id, for: profile)
            objectWillChange.send()
        }
    }

    func probeNode(_ tag: String, profile: UUID) {
        guard canProbe(profile: profile), let api = nodeAPI, probingNode == nil else { return }
        probingNode = tag
        nodeProbe = Task { [weak self] in
            let delay = try? await api.delay(tag: tag)
            guard let self, !Task.isCancelled else { return }
            nodeDelays[tag] = delay.map(NodeDelay.milliseconds) ?? .unavailable
            probingNode = nil
            nodeProbe = nil
        }
    }

    private func cancelProbe() {
        nodeProbe?.cancel(); nodeProbe = nil
        probingNode = nil
    }

    private func resetNodes() {
        guard nodeAPI != nil || nodeProfile != nil else { return }
        nodeAPI?.cancel(); nodeAPI = nil; nodeProfile = nil
        nodeChange?.cancel(); nodeChange = nil
        cancelProbe()
        liveChoices = [:]; nodeDelays = [:]; nodeMessage = nil; switchingNode = false
    }

    func restore() throws {
        defer { recoveryPending = proxy.isPending() }
        try proxy.restore()
    }

    func restoreInteractively() { stopInteractively() }

    private func stopInteractively() {
        let hadLAN = activeLAN != nil
        clearLAN()
        resetNodes()
        let token = UUID()
        generation = token
        operation?.cancel()
        phase = .stopping
        message = nil
        operation = Task { [weak self] in
            guard let self else { return }
            do { try restore() }
            catch {
                // Never leave the shared listener open during a system authorization dialog.
                if hadLAN { kernel.stop() }
                // macOS may expire the admin right during a long-running connection.
                await proxy.requestRecoveryAuthorization()
                guard generation == token, !Task.isCancelled else { return }
                do { try restore() }
                catch { message = "原系统代理尚未恢复：\(error.localizedDescription)" }
            }
            kernel.stop()
            let stopped = await kernel.waitForStop()
            guard generation == token else { return }
            phase = .off
            if !stopped, message == nil { message = "内核没有在预期时间内退出。请检查本地端口后重试。" }
            operation = nil
        }
    }

    func stop() throws {
        clearLAN()
        resetNodes()
        generation = UUID()
        let token = generation
        operation?.cancel()
        message = nil
        let wait = phase != .off
        phase = wait ? .stopping : .off
        defer {
            kernel.stop()
            operation = wait ? Task { [weak self] in
                guard let self else { return }
                let stopped = await kernel.waitForStop()
                guard generation == token else { return }
                phase = .off
                if !stopped { message = "内核没有在预期时间内退出。请检查本地端口后重试。" }
                operation = nil
            } : nil
        }
        try restore()
    }

    func prepareForQuit() async -> Bool {
        var restored = true
        do { try stop() }
        catch {
            await proxy.requestRecoveryAuthorization()
            do { try restore() }
            catch { message = error.localizedDescription; restored = false }
        }
        let stopped = await kernel.waitForStop()
        return stopped && restored
    }

    func removeProfiles() throws { try library.removeAll() }

    private func coreExited() {
        guard phase == .running else { return } // Startup and intentional shutdown handle their own errors.
        clearLAN()
        resetNodes()
        phase = .off
        message = "sing-box 意外退出。请检查所选配置后重试。"
        do { try restore() }
        catch { message = "sing-box 意外退出，原系统代理尚未恢复：\(error.localizedDescription)" }
    }

    func report(_ work: () throws -> Void) {
        message = nil
        do { try work() }
        catch { message = error.localizedDescription }
    }
}

@MainActor package final class SingBoxFeature: FeatureModule {
    package let featureID: FeatureID = .proxy
    package let actions: Set<ActionKind> = [.singBoxToggle]
    package var actionPresentation: [ActionKind: ActionPresentation] {
        [.singBoxToggle: .init(title: "开启或关闭代理", symbol: "network", detail: "代理")]
    }
    package var defaultCommands: [AppCommand] {
        [AppCommand(featureID: .proxy, templateID: "singbox.toggle", title: "开启或关闭代理", action: .singBoxToggle)]
    }

    private var _controller: SingBoxController?
    package var isRunning: Bool { _controller?.phase == .running || _controller?.phase == .starting }
    package var statusSummary: String {
        guard let controller = _controller else { return "已关闭" }
        switch controller.phase {
        case .off: return "已关闭"
        case .starting: return "启动中…"
        case .running: return "运行中"
        case .stopping: return "停止中…"
        }
    }
    package init() {}

    private func library(in host: AppStore) throws -> SingBoxProfiles {
        try SingBoxProfiles(
            url: host.preferencesDirectory.appendingPathComponent(featureID.rawValue + ".profiles.json"),
            secrets: .init(pluginID: featureID.rawValue)
        )
    }

    func controller(in host: AppStore) throws -> SingBoxController {
        if let existing = _controller { return existing }
        let controller = SingBoxController(
            library: try library(in: host),
            proxy: host.systemProxyClient(for: .proxy),
            directory: host.preferencesDirectory,
            isAllowed: { [weak host] in host?.isEnabled(.proxy) == true },
            requireSystemProxy: { [weak host] in
                guard let host else { throw PluginError.invalid("应用已关闭。") }
                try host.permissionClient(for: .proxy).require([.systemProxy])
            }
        )
        _controller = controller
        return controller
    }

    package func perform(_ command: AppCommand, in host: AppStore) async throws {
        guard command.action == .singBoxToggle, host.isEnabled(.proxy) else { return }
        try controller(in: host).toggle()
    }

    package func toggle(in host: AppStore) throws {
        guard host.isEnabled(.proxy) else { throw PluginError.invalid("请先启用网络代理。") }
        try controller(in: host).toggle()
    }

    private func stop(in host: AppStore) throws {
        if let controller = _controller { try controller.stop() }
        else { try host.systemProxyClient(for: .proxy).restore() }
    }

    package func didSetEnabled(_ enabled: Bool, in host: AppStore) {
        if !enabled {
            do { try stop(in: host) }
            catch { host.errorMessage = "代理已停止，但未能恢复原系统代理：\(error.localizedDescription)" }
        }
    }

    package func prepareForQuit() async -> Bool {
        guard let controller = _controller else { return true }
        return await controller.prepareForQuit()
    }
}

package struct SingBoxFeatureView: View {
    let feature: SingBoxFeature
    @EnvironmentObject private var store: AppStore
    @ViewState private var page = Page.workspace

    enum Page: String, CaseIterable {
        case workspace = "代理与节点"
        case shortcuts = "快捷键"
    }

    package init(feature: SingBoxFeature) { self.feature = feature }

    package var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FeaturePageHeader(
                title: FeatureID.proxy.title,
                summary: FeatureID.proxy.subtitle,
                selection: $page
            )

            Group {
                switch page {
                case .workspace:
                    ScrollView {
                        Group {
                            if let model = try? feature.controller(in: store) {
                                SingBoxView(model: model)
                            } else {
                                ContentUnavailableView(
                                    "无法打开网络代理",
                                    systemImage: "exclamationmark.triangle",
                                    description: Text("请检查代理配置文件是否可读。")
                                )
                            }
                        }
                        .padding(.horizontal, PanelLayout.contentInset)
                        .padding(.bottom, 16)
                    }
                    .scrollContentBackground(.hidden)
                case .shortcuts:
                    ScrollView {
                        FeatureShortcutsCard(
                            feature: .proxy,
                            title: "网络代理快捷键",
                            defaultCommands: feature.defaultCommands,
                            footer: "按下快捷键可快速开启或关闭系统代理。"
                        )
                        .padding(.horizontal, PanelLayout.contentInset)
                        .padding(.bottom, 16)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .id(page)
            .panelUnifiedOverlayScrollbar()
        }
    }
}
