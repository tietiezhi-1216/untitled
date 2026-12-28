import AppKit
import Combine
import Foundation

struct HostInstalledVersion: Equatable, Sendable {
    let version: String
    let build: String?
    static var current: Self {
        Self(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? HostInfo.version,
             build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
    }
    var display: String { build.map { "\(version)（\($0)）" } ?? version }
}

enum HostUpdateArchitecture: String, Sendable {
    case arm64, x86_64
    static var current: Self {
        #if arch(arm64)
        .arm64
        #else
        .x86_64
        #endif
    }
}

struct HostUpdateAsset: Equatable, Sendable {
    let name: String
    let url: URL
    let size: Int64
}

struct HostUpdateInstallation: Equatable, Sendable {
    let archive: HostUpdateAsset
    let checksum: HostUpdateAsset
}

struct HostSoftwareRelease: Equatable, Sendable {
    let version: String
    let title: String
    let notes: String
    let notesTruncated: Bool
    let publishedAt: Date?
    let pageURL: URL
    let hasCompatibleArchive: Bool
    let installation: HostUpdateInstallation?

    init(version: String, title: String, notes: String, notesTruncated: Bool, publishedAt: Date?,
         pageURL: URL, hasCompatibleArchive: Bool, installation: HostUpdateInstallation? = nil) {
        self.version = version; self.title = title; self.notes = notes; self.notesTruncated = notesTruncated
        self.publishedAt = publishedAt; self.pageURL = pageURL; self.hasCompatibleArchive = hasCompatibleArchive
        self.installation = installation
    }

    enum Comparison { case newer, current, ahead, unknown }
    func compare(to installed: HostInstalledVersion) -> Comparison {
        guard let current = Version(installed.version), let published = Version(version) else { return .unknown }
        if current < published { return .newer }
        return current == published ? .current : .ahead
    }
    func downloadPage(for installed: HostInstalledVersion) -> URL? {
        compare(to: installed) == .newer && hasCompatibleArchive ? pageURL : nil
    }
    func installPackage(for installed: HostInstalledVersion) -> HostUpdateInstallation? {
        compare(to: installed) == .newer ? installation : nil
    }
}

enum HostUpdateReport: Equatable, Sendable {
    case unpublished
    case release(HostSoftwareRelease)
}

enum HostUpdateError: LocalizedError {
    case invalidSource, invalidRelease, tooLarge, rateLimited, http(Int), network
    var errorDescription: String? {
        switch self {
        case .invalidSource: "更新来源无效，请前往项目发布页确认。"
        case .invalidRelease: "版本信息不完整或来源不匹配，请稍后重试。"
        case .tooLarge: "发布信息超过大小限制，请前往发布页查看。"
        case .rateLimited: "GitHub 暂时限制了更新请求，请稍后重试或查看发布记录。"
        case .http(let code): "发布服务暂时不可用（HTTP \(code)），请稍后重试。"
        case .network: "无法连接更新服务，请检查网络后重试。"
        }
    }
}

struct HostUpdateHTTPResponse: Sendable {
    let url: URL
    let status: Int
    let data: Data
}

protocol HostUpdateChecking: Sendable {
    func check() async throws -> HostUpdateReport
}

/// Ephemeral metadata requests and update downloads. No credentials or cookies are attached.
/// Scheduling and on-demand preparation live in `HostSoftwareUpdate`.
struct HostUpdateClient: HostUpdateChecking {
    static let maximumBytes = 4 * 1024 * 1024
    private static let pageSize = 100
    private static let maximumPages = 20
    static let maximumNoteBytes = 16 * 1024
    static let maximumArchiveBytes: Int64 = 300 * 1024 * 1024
    static let maximumChecksumBytes: Int64 = 16 * 1024
    static let checksumAssetName = "SHA256SUMS.txt"
    typealias Loader = @Sendable (URLRequest, Int) async throws -> HostUpdateHTTPResponse
    let repository: URL
    let architecture: HostUpdateArchitecture
    private let loader: Loader

    init(repository: URL = HostInfo.repository, architecture: HostUpdateArchitecture = .current,
         loader: @escaping Loader = HostUpdateClient.load) {
        self.repository = repository; self.architecture = architecture; self.loader = loader
    }

    func check() async throws -> HostUpdateReport {
        let components = repository.path.split(separator: "/")
        guard Self.isHTTPS(repository, host: "github.com"), components.count == 2,
              components.allSatisfy({ $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil })
        else { throw HostUpdateError.invalidSource }
        let repoPath = components.joined(separator: "/")
        var best: Candidate?
        var remainingBytes = Self.maximumBytes
        for page in 1...Self.maximumPages {
            try Task.checkCancellation()
            let payloads = try await releases(repoPath: repoPath, page: page, remainingBytes: &remainingBytes)
            for payload in payloads {
                guard let candidate = try hostCandidate(from: payload, repoPath: repoPath) else { continue }
                if best.map({ Self.isHigherCandidate(candidate, than: $0) }) != false {
                    best = candidate
                }
            }
            if payloads.count < Self.pageSize {
                return best.map { .release($0.release) } ?? .unpublished
            }
        }
        throw HostUpdateError.tooLarge
    }

    private func releases(repoPath: String, page: Int, remainingBytes: inout Int) async throws -> [Payload] {
        guard remainingBytes > 0 else { throw HostUpdateError.tooLarge }
        let endpoint = URL(string: "https://api.github.com/repos/\(repoPath)/releases?per_page=\(Self.pageSize)&page=\(page)")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Untitled/\(HostInfo.version)", forHTTPHeaderField: "User-Agent")
        let response = try await loader(request, remainingBytes)
        try Task.checkCancellation()
        guard response.url == endpoint else { throw HostUpdateError.invalidSource }
        if response.status == 404 && page == 1 { return [] }
        if response.status == 403 || response.status == 429 { throw HostUpdateError.rateLimited }
        guard response.status == 200 else { throw HostUpdateError.http(response.status) }
        guard response.data.count <= remainingBytes else { throw HostUpdateError.tooLarge }
        remainingBytes -= response.data.count
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payloads = try? decoder.decode([Payload].self, from: response.data),
              payloads.count <= Self.pageSize else {
            throw HostUpdateError.invalidRelease
        }
        return payloads
    }

    private struct Candidate {
        let parsed: Version
        let release: HostSoftwareRelease
    }

    private func hostCandidate(from payload: Payload, repoPath: String) throws -> Candidate? {
        guard !payload.draft, payload.published_at != nil else { return nil }
        let tag = payload.tag_name
        guard tag.utf8.count <= 64, !tag.hasPrefix("plugin-") else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard version.range(of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$"#, options: .regularExpression) != nil,
              let parsedVersion = Version(version) else {
            return nil
        }
        guard payload.assets.count <= 256 else { throw HostUpdateError.invalidRelease }
        let page = URL(string: "https://github.com/\(repoPath)/releases/tag/\(tag)")!
        guard payload.html_url == page else { throw HostUpdateError.invalidSource }
        let downloadPrefix = "https://github.com/\(repoPath)/releases/download/\(tag)/"
        func matchingAsset(_ name: String, maximum: Int64? = nil) -> HostUpdateAsset? {
            guard let asset = payload.assets.first(where: { $0.name == name }),
                  asset.state == "uploaded", asset.size > 0,
                  maximum.map({ asset.size <= $0 }) ?? true,
                  asset.browser_download_url == URL(string: downloadPrefix + name) else { return nil }
            return HostUpdateAsset(name: name, url: asset.browser_download_url, size: asset.size)
        }
        let archiveNames = [architecture.rawValue, "universal"].flatMap { arch in
            ["zip", "dmg"].map { "Untitled-macOS-\(arch)-\(tag).\($0)" }
        }
        let compatibleArchive = archiveNames.first { matchingAsset($0) != nil }
        let zipNames = [architecture.rawValue, "universal"].map { "Untitled-macOS-\($0)-\(tag).zip" }
        var installation: HostUpdateInstallation?
        if let archive = zipNames.lazy.compactMap({ matchingAsset($0, maximum: Self.maximumArchiveBytes) }).first,
           let checksum = matchingAsset(Self.checksumAssetName, maximum: Self.maximumChecksumBytes),
           archive.size <= Self.maximumArchiveBytes {
            installation = HostUpdateInstallation(archive: archive, checksum: checksum)
        }
        let notes = payload.body ?? ""
        let truncated = notes.utf8.count > Self.maximumNoteBytes
        let release = HostSoftwareRelease(
            version: version,
            title: Self.boundedText(payload.name ?? tag, maximumBytes: 320),
            notes: Self.boundedText(notes, maximumBytes: Self.maximumNoteBytes),
            notesTruncated: truncated,
            publishedAt: payload.published_at,
            pageURL: page,
            hasCompatibleArchive: compatibleArchive != nil,
            installation: installation
        )
        return Candidate(parsed: parsedVersion, release: release)
    }

    private static func isHigherCandidate(_ candidate: Candidate, than existing: Candidate) -> Bool {
        if candidate.parsed != existing.parsed {
            return candidate.parsed > existing.parsed
        }
        if candidate.release.hasCompatibleArchive != existing.release.hasCompatibleArchive {
            return candidate.release.hasCompatibleArchive
        }
        if (candidate.release.installation != nil) != (existing.release.installation != nil) {
            return candidate.release.installation != nil
        }
        return (candidate.release.publishedAt ?? .distantPast) > (existing.release.publishedAt ?? .distantPast)
    }

    private static func boundedText(_ text: String, maximumBytes: Int) -> String {
        var bytes = Data(text.utf8.prefix(maximumBytes))
        while String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }
    private struct Payload: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let published_at: Date?
        let html_url: URL
        let draft: Bool
        let assets: [Asset]
    }
    private struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
        let size: Int64
        let state: String
    }
    private static func isHTTPS(_ url: URL, host: String) -> Bool {
        url.scheme == "https" && url.host == host && url.port == nil && url.user == nil && url.password == nil
            && url.query == nil && url.fragment == nil
    }

    private static func load(_ request: URLRequest, limit: Int) async throws -> HostUpdateHTTPResponse {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20; configuration.timeoutIntervalForResource = 25
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse, response.url == request.url, let url = response.url else {
                throw HostUpdateError.invalidSource
            }
            guard response.statusCode == 200 else { return .init(url: url, status: response.statusCode, data: Data()) }
            guard response.expectedContentLength <= limit else { throw HostUpdateError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw HostUpdateError.tooLarge }
                data.append(byte)
            }
            try Task.checkCancellation()
            return .init(url: url, status: response.statusCode, data: data)
        } onCancel: { session.invalidateAndCancel() }
    }
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

enum HostUpdateInstallState: Equatable, Sendable {
    case idle
    case preparing(phase: HostUpdatePreparationProgress.Phase, fraction: Double?)
    case installing

    var isPreparing: Bool {
        if case .preparing = self { return true }
        return false
    }
}

@MainActor package final class HostSoftwareUpdate: ObservableObject {
    let installed: HostInstalledVersion
    @Published private(set) var isChecking = false
    @Published private(set) var isCancelling = false
    @Published private(set) var report: HostUpdateReport?
    @Published private(set) var message: String?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var installState: HostUpdateInstallState = .idle
    @Published private(set) var installError: String?
    @Published private(set) var isCancellingInstall = false
    @Published private(set) var preparedVersion: String?
    package private(set) var readyToTerminateAfterInstall = false
    package var prepareForQuit: @MainActor () async -> Bool = { true }
    package var restoreAfterQuitFailed: @MainActor () -> Void = {}
    package var terminateApplication: @MainActor () -> Void = {
        HostSoftwareUpdate.scheduleApplicationTermination()
    }
    private let client: any HostUpdateChecking
    private let preparer: any HostUpdatePreparing
    private let installer: any HostUpdateInstalling
    private let installAvailability: HostUpdateInstallAvailability
    private let backgroundCheckInterval: Duration
    private let backgroundCheckSleep: @MainActor (Duration) async throws -> Void
    private var task: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?
    private var preparedUpdate: HostPreparedUpdate?
    private var preparedRelease: HostSoftwareRelease?
    private var generation: UInt64 = 0

    package convenience init() {
        self.init(installed: .current, client: HostUpdateClient())
    }

    init(installed: HostInstalledVersion = .current,
         client: any HostUpdateChecking = HostUpdateClient(),
         preparer: any HostUpdatePreparing = HostUpdatePreparer(),
         installer: any HostUpdateInstalling = HostUpdateInstaller(),
         installAvailability: HostUpdateInstallAvailability? = nil,
         backgroundCheckInterval: Duration = .seconds(6 * 60 * 60),
         backgroundCheckSleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.installed = installed
        self.client = client
        self.preparer = preparer
        self.installer = installer
        self.installAvailability = installAvailability ?? .current()
        self.backgroundCheckInterval = backgroundCheckInterval
        self.backgroundCheckSleep = backgroundCheckSleep
    }
    deinit {
        backgroundTask?.cancel()
        task?.cancel()
        installTask?.cancel()
        if let preparedUpdate {
            try? FileManager.default.removeItem(at: preparedUpdate.workDirectory)
        }
    }

    var canInstallAutomatically: Bool { installAvailability.context != nil }
    var installUnavailableReason: String? { installAvailability.unavailableReason }
    var isPreparingUpdate: Bool { installState.isPreparing }
    var isInstallingUpdate: Bool { installState == .installing }
    var isUpdatePrepared: Bool { preparedVersion != nil }
    var installFraction: Double? {
        guard case .preparing(let phase, let fraction) = installState, phase == .archive else { return nil }
        return fraction
    }
    var installStatus: String? {
        switch installState {
        case .idle: return nil
        case .preparing(let phase, let fraction):
            if isCancellingInstall { return "正在取消更新…" }
            switch phase {
            case .checksum: return "正在获取校验信息…"
            case .archive:
                if let fraction { return "正在下载更新… \(Int((fraction * 100).rounded()))%" }
                return "正在下载更新…"
            case .verifying: return "正在校验安装包…"
            case .extracting: return "正在解压更新…"
            case .validating: return "正在验证签名…"
            }
        case .installing: return "正在安装并重启…"
        }
    }
    var availableRelease: HostSoftwareRelease? {
        guard case .release(let release) = report, release.compare(to: installed) == .newer else { return nil }
        return release
    }
    package var hasUpdatePrompt: Bool {
        if isPreparingUpdate || isInstallingUpdate || preparedVersion != nil { return true }
        return availableRelease?.hasCompatibleArchive == true
    }

    /// Starts background metadata checks for installed, auto-updatable Developer ID builds.
    /// The first check runs immediately; later checks repeat at `backgroundCheckInterval`.
    package func startBackgroundUpdates() {
        guard installAvailability.context != nil, backgroundTask == nil else { return }
        let interval = backgroundCheckInterval
        let sleep = backgroundCheckSleep
        backgroundTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let check = self?.beginCheck(autoPrepare: true) {
                    await check.value
                }
                if Task.isCancelled { return }
                guard self != nil else { return }
                do { try await sleep(interval) } catch { return }
            }
        }
    }

    /// Stops background work and removes a pre-downloaded update when the app terminates
    /// normally. During an in-app install the staged helper owns replacement and cleanup.
    package func prepareForTermination() {
        backgroundTask?.cancel()
        backgroundTask = nil
        guard installState != .installing else { return }
        task?.cancel()
        task = nil
        isChecking = false
        isCancelling = false
        if installState.isPreparing {
            installTask?.cancel()
            installTask = nil
            installState = .idle
            isCancellingInstall = false
        }
        generation &+= 1
        removePreparedUpdateImmediately()
    }

    func check() {
        _ = beginCheck(autoPrepare: false)
    }

    @discardableResult
    private func beginCheck(autoPrepare: Bool) -> Task<Void, Never>? {
        guard task == nil, installTask == nil, installState == .idle else { return nil }
        generation &+= 1
        let expected = generation, client = client
        isChecking = true; isCancelling = false
        if !autoPrepare { message = nil; installError = nil }
        let newTask = Task { @MainActor [weak self] in
            do {
                let report = try await client.check()
                try Task.checkCancellation()
                guard let self, self.generation == expected else { return }
                self.message = nil
                self.apply(report)
                self.isChecking = false; self.isCancelling = false; self.task = nil
                if autoPrepare { self.startAutomaticPreparationIfAvailable() }
            } catch {
                guard let self, self.generation == expected else { return }
                self.isChecking = false; self.isCancelling = false; self.task = nil
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                if !autoPrepare {
                    self.message = (error as? HostUpdateError)?.errorDescription ?? HostUpdateError.network.errorDescription
                }
            }
        }
        task = newTask
        return newTask
    }

    private func apply(_ newReport: HostUpdateReport) {
        report = newReport
        checkedAt = Date()
        if let preparedRelease {
            guard case .release(let release) = newReport, release == preparedRelease else {
                discardPreparedUpdate()
                if availableRelease == nil { installError = nil }
                return
            }
        }
        if availableRelease == nil { installError = nil }
    }

    private func startAutomaticPreparationIfAvailable() {
        guard let release = availableRelease,
              let installation = release.installPackage(for: installed),
              let context = installAvailability.context,
              installTask == nil, task == nil, installState == .idle else { return }
        if let preparedRelease, preparedRelease == release, preparedUpdate != nil { return }
        if preparedUpdate != nil { discardPreparedUpdate() }
        startPreparation(installation, release: release, context: context, installAfterPreparation: false)
    }

    private func discardPreparedUpdate() {
        guard let prepared = preparedUpdate else {
            preparedRelease = nil
            preparedVersion = nil
            return
        }
        preparedUpdate = nil; preparedRelease = nil; preparedVersion = nil
        let preparer = self.preparer
        Task { await preparer.discard(prepared) }
    }

    private func removePreparedUpdateImmediately() {
        let prepared = preparedUpdate
        preparedUpdate = nil; preparedRelease = nil; preparedVersion = nil
        if let prepared { try? FileManager.default.removeItem(at: prepared.workDirectory) }
    }

    func cancel() {
        guard let task else { return }
        // Keep ownership until cancellation actually drains; repeated cancel/retry
        // must not accumulate old requests while a service is slow to finish.
        isCancelling = true; task.cancel()
    }

    func installUpdate() {
        guard task == nil, installTask == nil, installState == .idle,
              let context = installAvailability.context else { return }
        if let prepared = preparedUpdate, let release = preparedRelease,
           let report, case .release(let current) = report,
           current == release, prepared.version == release.version,
           release.compare(to: installed) == .newer,
           release.installPackage(for: installed) != nil {
            startPreparedInstall(prepared, context: context)
            return
        }
        guard let release = installableRelease,
              let installation = release.installPackage(for: installed) else { return }
        if preparedUpdate != nil { discardPreparedUpdate() }
        startPreparation(installation, release: release, context: context, installAfterPreparation: true)
    }

    private func startPreparation(_ installation: HostUpdateInstallation, release: HostSoftwareRelease,
                                  context: HostUpdateInstallContext, installAfterPreparation: Bool) {
        guard task == nil, installTask == nil, installState == .idle else { return }
        generation &+= 1
        let expected = generation
        let preparer = self.preparer, installer = self.installer
        let progressBox = HostSoftwareUpdateWeakBox(self)
        installError = nil; isCancellingInstall = false
        installState = .preparing(phase: .checksum, fraction: nil)
        installTask = Task { @MainActor [weak self] in
            var prepared: HostPreparedUpdate?
            var staging: HostUpdateInstallStaging?
            var preparedForQuit = false
            do {
                let result = try await preparer.prepare(
                    installation, version: release.version, context: context
                ) { progress in
                    Task { @MainActor in
                        progressBox.value?.applyInstallProgress(progress, generation: expected)
                    }
                }
                try Task.checkCancellation()
                prepared = result
                guard let self, self.generation == expected else {
                    await preparer.discard(result)
                    return
                }
                if !installAfterPreparation {
                    self.preparedUpdate = result
                    self.preparedRelease = release
                    self.preparedVersion = result.version
                    self.installState = .idle
                    self.installTask = nil
                    self.isCancellingInstall = false
                    prepared = nil
                    return
                }
                staging = try await installer.stage(result, context: context)
                try Task.checkCancellation()
                guard self.generation == expected else {
                    if let staging { await installer.cancel(staging) }
                    await preparer.discard(result)
                    return
                }
                self.installState = .installing
                let ready = await self.prepareForQuit()
                preparedForQuit = ready
                try Task.checkCancellation()
                guard ready else { throw HostUpdateInstallError.quitBlocked }
                if let staging {
                    try await installer.launch(staging, context: context)
                }
                guard self.generation == expected else { return }
                self.installTask = nil
                self.readyToTerminateAfterInstall = true
                self.terminateApplication()
            } catch {
                if let staging { await installer.cancel(staging) }
                if let prepared { await preparer.discard(prepared) }
                if preparedForQuit { self?.restoreAfterQuitFailed() }
                guard let self, self.generation == expected else { return }
                self.installTask = nil
                self.isCancellingInstall = false
                self.installState = .idle
                if Task.isCancelled || error is CancellationError { return }
                self.installError = Self.installDescription(error)
            }
        }
    }

    private func startPreparedInstall(_ prepared: HostPreparedUpdate, context: HostUpdateInstallContext) {
        guard task == nil, installTask == nil, installState == .idle else { return }
        generation &+= 1
        let expected = generation
        let preparer = self.preparer, installer = self.installer
        installError = nil; isCancellingInstall = false
        installState = .preparing(phase: .validating, fraction: nil)
        preparedUpdate = nil; preparedRelease = nil; preparedVersion = nil
        installTask = Task { @MainActor [weak self] in
            var staging: HostUpdateInstallStaging?
            var preparedForQuit = false
            do {
                try Task.checkCancellation()
                staging = try await installer.stage(prepared, context: context)
                try Task.checkCancellation()
                guard let self, self.generation == expected else {
                    if let staging { await installer.cancel(staging) }
                    await preparer.discard(prepared)
                    return
                }
                self.installState = .installing
                let ready = await self.prepareForQuit()
                preparedForQuit = ready
                try Task.checkCancellation()
                guard ready else { throw HostUpdateInstallError.quitBlocked }
                if let staging {
                    try await installer.launch(staging, context: context)
                }
                guard self.generation == expected else { return }
                self.installTask = nil
                self.readyToTerminateAfterInstall = true
                self.terminateApplication()
            } catch {
                if let staging { await installer.cancel(staging) }
                await preparer.discard(prepared)
                if preparedForQuit { self?.restoreAfterQuitFailed() }
                guard let self, self.generation == expected else { return }
                self.installTask = nil
                self.isCancellingInstall = false
                self.installState = .idle
                if Task.isCancelled || error is CancellationError { return }
                self.installError = Self.installDescription(error)
            }
        }
    }

    func cancelInstall() {
        guard let installTask, installState.isPreparing else { return }
        isCancellingInstall = true
        installTask.cancel()
    }

    private func applyInstallProgress(_ progress: HostUpdatePreparationProgress, generation expected: UInt64) {
        guard generation == expected, installState.isPreparing, !isCancellingInstall else { return }
        installState = .preparing(phase: progress.phase, fraction: progress.fraction)
    }

    private var installableRelease: HostSoftwareRelease? {
        guard task == nil, !isChecking, message == nil else { return nil }
        return availableRelease
    }
    private static func scheduleApplicationTermination() {
        // Defer `terminate(_:)` off the serial libdispatch main queue so AppKit's
        // nested `_shouldTerminate` run loop cannot deadlock `@MainActor` tasks.
        let runLoop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated {
                NSApplication.shared.terminate(nil)
            }
        }
        CFRunLoopWakeUp(runLoop)
    }

    private static func installDescription(_ error: Error) -> String {
        if let error = error as? HostUpdateInstallError {
            return error.errorDescription ?? "更新失败，请重试；也可前往发布页手动下载。"
        }
        if let error = error as? HostUpdateError {
            return error.errorDescription ?? "更新失败，请重试；也可前往发布页手动下载。"
        }
        return "更新失败，请重试；也可前往发布页手动下载。"
    }
}

private final class HostSoftwareUpdateWeakBox: @unchecked Sendable {
    weak var value: HostSoftwareUpdate?

    init(_ value: HostSoftwareUpdate) {
        self.value = value
    }
}
