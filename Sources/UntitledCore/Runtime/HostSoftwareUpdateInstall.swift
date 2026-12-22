import CryptoKit
import Foundation
import Security

struct HostUpdateInstallContext: Equatable, Sendable {
    let appURL: URL
    let bundleIdentifier: String
    let teamIdentifier: String
    let version: String
    let backupDirectory: URL

    static func current(bundle: Bundle = .main) -> HostUpdateInstallAvailability {
        let appURL = bundle.bundleURL.standardizedFileURL
        guard appURL.pathExtension == "app", appURL.lastPathComponent == "Untitled.app" else {
            return .unavailable("当前运行的是开发构建，请前往发布页下载。")
        }
        guard !appURL.path.contains("/AppTranslocation/") else {
            return .unavailable("请先将 Untitled 移到“应用程序”文件夹后再自动更新。")
        }
        guard let bundleIdentifier = bundle.bundleIdentifier, bundleIdentifier == HostInfo.bundleIdentifier else {
            return .unavailable("当前应用身份与发布渠道不匹配，请前往发布页下载。")
        }
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              Version(version) != nil else {
            return .unavailable("当前版本信息无法校验，请前往发布页下载。")
        }
        guard let teamIdentifier = HostUpdateAppValidator.developerTeamIdentifier(appAt: appURL) else {
            return .unavailable("当前运行的是临时签名构建，无法自动更新；请前往发布页下载。")
        }
        let parent = appURL.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path),
              FileManager.default.isWritableFile(atPath: parent.path) else {
            return .unavailable("应用所在目录不可写入，无法自动更新；请前往发布页下载。")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let backupDirectory = support
            .appendingPathComponent(HostInfo.name, isDirectory: true)
            .appendingPathComponent("InstallBackups", isDirectory: true)
        return .available(HostUpdateInstallContext(
            appURL: appURL,
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: teamIdentifier,
            version: version,
            backupDirectory: backupDirectory
        ))
    }
}

enum HostUpdateInstallAvailability: Equatable, Sendable {
    case available(HostUpdateInstallContext)
    case unavailable(String)

    static func current(bundle: Bundle = .main) -> Self {
        HostUpdateInstallContext.current(bundle: bundle)
    }

    var context: HostUpdateInstallContext? {
        if case .available(let context) = self { return context }
        return nil
    }
    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

struct HostUpdatePreparationProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case checksum, archive, verifying, extracting, validating }
    let phase: Phase
    let completedBytes: Int64
    let totalBytes: Int64

    var fraction: Double? {
        guard phase == .archive, totalBytes > 0 else { return nil }
        return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
    }
}

struct HostPreparedUpdate: Equatable, Sendable {
    let version: String
    let appURL: URL
    let workDirectory: URL
}

enum HostUpdateInstallError: LocalizedError, Equatable {
    case invalidPackage
    case invalidChecksum
    case checksumMismatch
    case downloadHTTP(Int)
    case downloadFailed
    case sizeMismatch
    case extractionFailed
    case signatureInvalid
    case installLocationUnavailable
    case quitBlocked

    var errorDescription: String? {
        switch self {
        case .invalidPackage: "更新包内容或来源无效，已停止安装；请前往发布页手动下载。"
        case .invalidChecksum: "更新校验文件无效，已停止安装；请稍后重试或前往发布页下载。"
        case .checksumMismatch: "更新包 SHA-256 校验失败，已停止安装。"
        case .downloadHTTP(let code):
            code == 403 || code == 429
                ? "更新下载被暂时限制，请稍后重试或前往发布页下载。"
                : "更新下载服务暂时不可用（HTTP \(code)），请稍后重试。"
        case .downloadFailed: "下载更新失败，请检查网络后重试。"
        case .sizeMismatch: "更新包大小与发布信息不一致，已停止安装。"
        case .extractionFailed: "无法解压更新包，请检查磁盘空间后重试。"
        case .signatureInvalid: "更新包签名、来源或版本校验未通过，已停止安装。"
        case .installLocationUnavailable: "无法写入应用所在目录或准备替换文件，请前往发布页手动下载。"
        case .quitBlocked: "当前工作尚未保存，未执行更新；请先处理后再重试。"
        }
    }
}

protocol HostUpdateFileDownloading: Sendable {
    func download(_ asset: HostUpdateAsset, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws
}

protocol HostUpdateArchiveExtracting: Sendable {
    func extract(archive: URL, to directory: URL) throws
}

protocol HostUpdateAppValidating: Sendable {
    func validate(appAt appURL: URL, version: String, context: HostUpdateInstallContext) throws
}

protocol HostUpdatePreparing: Sendable {
    func prepare(_ installation: HostUpdateInstallation, version: String, context: HostUpdateInstallContext,
                 progress: @escaping @Sendable (HostUpdatePreparationProgress) -> Void) async throws -> HostPreparedUpdate
    func discard(_ prepared: HostPreparedUpdate) async
}

extension HostUpdatePreparing {
    func discard(_ prepared: HostPreparedUpdate) async {
        try? FileManager.default.removeItem(at: prepared.workDirectory)
    }
}

protocol HostUpdateInstalling: Sendable {
    func stage(_ prepared: HostPreparedUpdate, context: HostUpdateInstallContext) async throws -> HostUpdateInstallStaging
    func launch(_ staging: HostUpdateInstallStaging, context: HostUpdateInstallContext) async throws
    func cancel(_ staging: HostUpdateInstallStaging) async
}

/// One authenticated, no-redirect metadata request or a single explicitly approved
/// archive download. GitHub release binaries redirect to githubusercontent.com;
/// only HTTPS GitHub hosts are followed and no credentials or cookies are attached.
struct HostUpdateFileDownloader: HostUpdateFileDownloading {
    static let maximumRedirects = 5
    static let requestTimeout: TimeInterval = 30
    static let resourceTimeout: TimeInterval = 600

    func download(_ asset: HostUpdateAsset, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
        guard asset.size > 0, asset.size <= maximumBytes, Self.isAllowedAssetURL(asset.url) else {
            throw HostUpdateInstallError.invalidPackage
        }
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = Self.requestTimeout
        configuration.timeoutIntervalForResource = Self.resourceTimeout
        let delegate = HostUpdateDownloadDelegate(
            destination: destination,
            expectedSize: asset.size,
            maximumBytes: maximumBytes,
            progress: progress
        )
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: asset.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.requestTimeout)
        request.setValue("Untitled/\(HostInfo.version)", forHTTPHeaderField: "User-Agent")
        do {
            _ = try await withTaskCancellationHandler {
                try await delegate.start(session: session, request: request)
            } onCancel: {
                delegate.cancel()
                session.invalidateAndCancel()
            }
            try Task.checkCancellation()
        } catch let error as HostUpdateInstallError {
            try? FileManager.default.removeItem(at: destination)
            throw error
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw HostUpdateInstallError.downloadFailed
        }
    }

    static func isAllowedAssetURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.port == nil
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && url.path.contains("/releases/download/")
    }

    static func isAllowedResponseURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              let host = url.host else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }
}

private final class HostUpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<URL, Error>?
        var outcome: Result<URL, Error>?
        var finished = false
        var redirects = 0
        var lastReported: Int64 = 0
    }

    private let lock = NSLock()
    private var state = State()
    private let destination: URL
    private let expectedSize: Int64
    private let maximumBytes: Int64
    private let progress: @Sendable (Int64, Int64) -> Void

    init(destination: URL, expectedSize: Int64, maximumBytes: Int64,
         progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.expectedSize = expectedSize
        self.maximumBytes = maximumBytes
        self.progress = progress
    }

    func start(session: URLSession, request: URLRequest) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            lock.lock()
            if let outcome = state.outcome {
                lock.unlock()
                continuation.resume(with: outcome)
                return
            }
            state.continuation = continuation
            lock.unlock()
            session.downloadTask(with: request).resume()
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        if state.finished {
            lock.unlock()
            return
        }
        state.finished = true
        state.outcome = result
        let continuation = state.continuation
        state.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let completed = min(max(totalBytesWritten, 0), expectedSize)
        let threshold = max(expectedSize / 100, 32 * 1024)
        lock.lock()
        let report = completed == expectedSize || completed - state.lastReported >= threshold
        if report { state.lastReported = completed }
        lock.unlock()
        if report { progress(completed, expectedSize) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, HostUpdateFileDownloader.isAllowedResponseURL(url) else {
            completionHandler(nil)
            return
        }
        lock.lock()
        state.redirects += 1
        let redirects = state.redirects
        lock.unlock()
        completionHandler(redirects <= HostUpdateFileDownloader.maximumRedirects ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(HostUpdateInstallError.invalidPackage))
            return
        }
        guard http.statusCode == 200 else {
            finish(.failure(HostUpdateInstallError.downloadHTTP(http.statusCode)))
            return
        }
        guard let finalURL = http.url, HostUpdateFileDownloader.isAllowedResponseURL(finalURL) else {
            finish(.failure(HostUpdateInstallError.invalidPackage))
            return
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: location.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size == expectedSize, size > 0, size <= maximumBytes else {
            finish(.failure(HostUpdateInstallError.sizeMismatch))
            return
        }
        do {
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fileManager.removeItem(at: destination)
            do {
                try fileManager.moveItem(at: location, to: destination)
            } catch {
                try fileManager.copyItem(at: location, to: destination)
            }
            finish(.success(destination))
        } catch {
            finish(.failure(HostUpdateInstallError.downloadFailed))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else {
            finish(.failure(HostUpdateInstallError.downloadFailed))
            return
        }
        if Task.isCancelled || (error as? URLError)?.code == .cancelled {
            finish(.failure(CancellationError()))
        } else {
            finish(.failure(HostUpdateInstallError.downloadFailed))
        }
    }
}

struct HostUpdateDittoExtractor: HostUpdateArchiveExtracting {
    func extract(archive: URL, to directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let status = try HostUpdateProcess.run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path])
            guard status == 0 else { throw HostUpdateInstallError.extractionFailed }
        } catch let error as HostUpdateInstallError {
            throw error
        } catch {
            throw HostUpdateInstallError.extractionFailed
        }
    }
}

struct HostUpdateAppValidator: HostUpdateAppValidating {
    static let hardenedRuntimeFlag = 0x10000
    private let distributionCheck: @Sendable (URL) throws -> Void

    init(distributionCheck: @escaping @Sendable (URL) throws -> Void = HostUpdateAppValidator.systemDistributionCheck) {
        self.distributionCheck = distributionCheck
    }

    func validate(appAt appURL: URL, version: String, context: HostUpdateInstallContext) throws {
        guard Self.isDirectory(appURL), appURL.lastPathComponent == "Untitled.app" else {
            throw HostUpdateInstallError.invalidPackage
        }
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let infoValues = try? infoURL.resourceValues(forKeys: [.fileSizeKey]),
              let infoSize = infoValues.fileSize, infoSize > 0, infoSize <= 256 * 1024,
              let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let info = plist as? [String: Any] else {
            throw HostUpdateInstallError.invalidPackage
        }
        guard info["CFBundleIdentifier"] as? String == context.bundleIdentifier,
              info["CFBundleIdentifier"] as? String == HostInfo.bundleIdentifier,
              info["CFBundleExecutable"] as? String == "Untitled",
              info["CFBundleShortVersionString"] as? String == version,
              let build = info["CFBundleVersion"] as? String,
              build.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil else {
            throw HostUpdateInstallError.invalidPackage
        }
        let executable = appURL.appendingPathComponent("Contents/MacOS/Untitled")
        guard Self.isRegularFile(executable), FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw HostUpdateInstallError.invalidPackage
        }
        guard context.teamIdentifier.range(of: #"^[A-Za-z0-9]{10}$"#, options: .regularExpression) != nil,
              context.bundleIdentifier.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw HostUpdateInstallError.signatureInvalid
        }
        let requirementText = "identifier \"\(context.bundleIdentifier)\" and anchor apple generic "
            + "and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ "
            + "and certificate leaf[subject.OU] = \"\(context.teamIdentifier)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw HostUpdateInstallError.signatureInvalid
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess, let code else {
            throw HostUpdateInstallError.signatureInvalid
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
            | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw HostUpdateInstallError.signatureInvalid
        }
        var signingInfo: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
              let info = signingInfo as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == context.bundleIdentifier,
              info[kSecCodeInfoTeamIdentifier as String] as? String == context.teamIdentifier,
              let signingFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.intValue,
              signingFlags & Self.hardenedRuntimeFlag != 0 else {
            throw HostUpdateInstallError.signatureInvalid
        }
        do {
            try distributionCheck(appURL)
        } catch {
            throw HostUpdateInstallError.signatureInvalid
        }
    }

    static func developerTeamIdentifier(appAt appURL: URL) -> String? {
        guard isDirectory(appURL), appURL.lastPathComponent == "Untitled.app" else { return nil }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            return nil
        }
        var signingInfo: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
              let info = signingInfo as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == HostInfo.bundleIdentifier,
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: #"^[A-Za-z0-9]{10}$"#, options: .regularExpression) != nil,
              let signingFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.intValue,
              signingFlags & hardenedRuntimeFlag != 0 else {
            return nil
        }
        return team
    }

    static func systemDistributionCheck(_ appURL: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/syspolicy_check") else { return }
        guard (try? HostUpdateProcess.run("/usr/bin/syspolicy_check", ["distribution", appURL.path])) == 0 else {
            throw HostUpdateInstallError.signatureInvalid
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
}

struct HostUpdatePreparer: HostUpdatePreparing {
    private static let maximumInfoBytes = 256 * 1024
    let downloader: any HostUpdateFileDownloading
    let extractor: any HostUpdateArchiveExtracting
    let validator: any HostUpdateAppValidating
    let workingRoot: URL?

    init(downloader: any HostUpdateFileDownloading = HostUpdateFileDownloader(),
         extractor: any HostUpdateArchiveExtracting = HostUpdateDittoExtractor(),
         validator: any HostUpdateAppValidating = HostUpdateAppValidator(),
         workingRoot: URL? = nil) {
        self.downloader = downloader
        self.extractor = extractor
        self.validator = validator
        self.workingRoot = workingRoot
    }

    func prepare(_ installation: HostUpdateInstallation, version: String, context: HostUpdateInstallContext,
                 progress: @escaping @Sendable (HostUpdatePreparationProgress) -> Void) async throws -> HostPreparedUpdate {
        guard Self.isSafeFilename(installation.archive.name),
              installation.archive.name.hasSuffix(".zip"),
              installation.archive.size > 0,
              installation.archive.size <= HostUpdateClient.maximumArchiveBytes,
              HostUpdateFileDownloader.isAllowedAssetURL(installation.archive.url),
              installation.checksum.name == HostUpdateClient.checksumAssetName,
              installation.checksum.size > 0,
              installation.checksum.size <= HostUpdateClient.maximumChecksumBytes,
              HostUpdateFileDownloader.isAllowedAssetURL(installation.checksum.url) else {
            throw HostUpdateInstallError.invalidPackage
        }
        let fileManager = FileManager.default
        let root = workingRoot ?? fileManager.temporaryDirectory
        let workDirectory = root.appendingPathComponent("UntitledUpdate-\(UUID().uuidString)", isDirectory: true)
        let checksumURL = workDirectory.appendingPathComponent(installation.checksum.name)
        let archiveURL = workDirectory.appendingPathComponent(installation.archive.name)
        let extractionDirectory = workDirectory.appendingPathComponent("extracted", isDirectory: true)
        do {
            try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            progress(.init(phase: .checksum, completedBytes: 0, totalBytes: installation.checksum.size))
            try await downloader.download(installation.checksum, to: checksumURL,
                                          maximumBytes: HostUpdateClient.maximumChecksumBytes) { _, _ in }
            try Task.checkCancellation()
            guard let checksumData = try? Data(contentsOf: checksumURL),
                  checksumData.count == Int(installation.checksum.size) else {
                throw HostUpdateInstallError.invalidChecksum
            }
            let expectedDigest = try Self.parseChecksum(checksumData, archiveName: installation.archive.name)

            progress(.init(phase: .archive, completedBytes: 0, totalBytes: installation.archive.size))
            try await downloader.download(installation.archive, to: archiveURL,
                                          maximumBytes: HostUpdateClient.maximumArchiveBytes) { completed, _ in
                progress(.init(phase: .archive, completedBytes: completed, totalBytes: installation.archive.size))
            }
            try Task.checkCancellation()
            guard let archiveSize = (try? fileManager.attributesOfItem(atPath: archiveURL.path))?[.size] as? NSNumber,
                  archiveSize.int64Value == installation.archive.size else {
                throw HostUpdateInstallError.sizeMismatch
            }

            progress(.init(phase: .verifying, completedBytes: 0, totalBytes: 0))
            guard try Self.sha256Hex(of: archiveURL) == expectedDigest else {
                throw HostUpdateInstallError.checksumMismatch
            }
            try Task.checkCancellation()

            progress(.init(phase: .extracting, completedBytes: 0, totalBytes: 0))
            try extractor.extract(archive: archiveURL, to: extractionDirectory)
            let entries = try fileManager.contentsOfDirectory(
                at: extractionDirectory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            )
            guard entries.count == 1, let appURL = entries.first,
                  appURL.lastPathComponent == "Untitled.app",
                  HostUpdateAppValidator.isDirectory(appURL) else {
                throw HostUpdateInstallError.invalidPackage
            }
            try Task.checkCancellation()

            progress(.init(phase: .validating, completedBytes: 0, totalBytes: 0))
            try validator.validate(appAt: appURL, version: version, context: context)
            try Task.checkCancellation()
            return HostPreparedUpdate(version: version, appURL: appURL, workDirectory: workDirectory)
        } catch {
            try? fileManager.removeItem(at: workDirectory)
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if let error = error as? HostUpdateInstallError { throw error }
            throw HostUpdateInstallError.downloadFailed
        }
    }

    static func parseChecksum(_ data: Data, archiveName: String) throws -> String {
        guard data.count > 0, data.count <= Int(HostUpdateClient.maximumChecksumBytes),
              let text = String(data: data, encoding: .utf8) else {
            throw HostUpdateInstallError.invalidChecksum
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasSuffix("\r") ? $0.dropLast() : $0 }
            .filter { !$0.isEmpty }
        guard lines.count == 1 else { throw HostUpdateInstallError.invalidChecksum }
        let line = lines[0]
        guard line.utf8.count == 66 + archiveName.utf8.count else {
            throw HostUpdateInstallError.invalidChecksum
        }
        let digestPart = line.prefix(64)
        let separatorStart = line.index(line.startIndex, offsetBy: 64)
        let separatorEnd = line.index(separatorStart, offsetBy: 2)
        guard line[separatorStart..<separatorEnd] == "  ",
              line[separatorEnd...] == archiveName,
              digestPart.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            throw HostUpdateInstallError.invalidChecksum
        }
        return String(digestPart)
    }

    static func isSafeFilename(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 160
            && name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    static func sha256Hex(of url: URL) throws -> String {
        var hasher = SHA256()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct HostUpdateInstallStaging: Equatable, Sendable {
    let stagedAppURL: URL
    let displacedAppURL: URL
    let backupURL: URL
    let workDirectory: URL
}

struct HostUpdateInstaller: HostUpdateInstalling {
    let parentPID: Int32
    let openTool: String

    init(parentPID: Int32 = ProcessInfo.processInfo.processIdentifier, openTool: String = "/usr/bin/open") {
        self.parentPID = parentPID
        self.openTool = openTool
    }

    func stage(_ prepared: HostPreparedUpdate, context: HostUpdateInstallContext) async throws -> HostUpdateInstallStaging {
        try Self.stage(prepared, context: context)
    }

    func launch(_ staging: HostUpdateInstallStaging, context: HostUpdateInstallContext) async throws {
        try Self.spawnHelper(staging: staging, context: context, parentPID: parentPID, openTool: openTool)
    }

    func cancel(_ staging: HostUpdateInstallStaging) async {
        try? FileManager.default.removeItem(at: staging.stagedAppURL)
        try? FileManager.default.removeItem(at: staging.backupURL)
    }

    static func stage(_ prepared: HostPreparedUpdate, context: HostUpdateInstallContext) throws -> HostUpdateInstallStaging {
        let fileManager = FileManager.default
        guard HostUpdateAppValidator.isDirectory(context.appURL), context.appURL.lastPathComponent == "Untitled.app",
              HostUpdateAppValidator.isDirectory(prepared.appURL), prepared.appURL.lastPathComponent == "Untitled.app",
              HostUpdateAppValidator.isDirectory(prepared.workDirectory),
              context.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
            throw HostUpdateInstallError.installLocationUnavailable
        }
        let parent = context.appURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parent.path) else {
            throw HostUpdateInstallError.installLocationUnavailable
        }
        do {
            try fileManager.createDirectory(at: context.backupDirectory, withIntermediateDirectories: true)
        } catch {
            throw HostUpdateInstallError.installLocationUnavailable
        }
        let token = String(UUID().uuidString.prefix(8))
        let backupURL = context.backupDirectory.appendingPathComponent("Untitled-\(context.version)-\(token).app")
        let stagedAppURL = parent.appendingPathComponent(".Untitled-update-\(UUID().uuidString).app")
        var stagedBackup = false
        do {
            guard try HostUpdateProcess.run("/usr/bin/ditto", [context.appURL.path, backupURL.path]) == 0,
                  HostUpdateAppValidator.isDirectory(backupURL) else {
                throw HostUpdateInstallError.installLocationUnavailable
            }
            stagedBackup = true
            guard try HostUpdateProcess.run("/usr/bin/ditto", [prepared.appURL.path, stagedAppURL.path]) == 0,
                  HostUpdateAppValidator.isDirectory(stagedAppURL) else {
                throw HostUpdateInstallError.installLocationUnavailable
            }
            return HostUpdateInstallStaging(
                stagedAppURL: stagedAppURL,
                displacedAppURL: parent.appendingPathComponent(".Untitled-old-\(UUID().uuidString).app"),
                backupURL: backupURL,
                workDirectory: prepared.workDirectory
            )
        } catch {
            if stagedBackup { try? fileManager.removeItem(at: backupURL) }
            try? fileManager.removeItem(at: stagedAppURL)
            if let error = error as? HostUpdateInstallError { throw error }
            throw HostUpdateInstallError.installLocationUnavailable
        }
    }

    private static func spawnHelper(staging: HostUpdateInstallStaging, context: HostUpdateInstallContext,
                                    parentPID: Int32, openTool: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", helperScript, "untitled-update",
            String(parentPID),
            context.appURL.path,
            staging.stagedAppURL.path,
            staging.displacedAppURL.path,
            staging.backupURL.path,
            staging.workDirectory.path,
            openTool
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static let helperScript = """
    pid="$1"
    app="$2"
    staged="$3"
    displaced="$4"
    backup="$5"
    workdir="$6"
    open_tool="$7"
    i=0
    while kill -0 "$pid" 2>/dev/null; do
      i=$((i + 1))
      if [ "$i" -ge 300 ]; then
        /bin/rm -rf "$staged" "$workdir"
        exit 1
      fi
      /bin/sleep 0.2
    done
    if [ ! -d "$app" ] || [ ! -d "$staged" ] || [ ! -d "$backup" ]; then
      /bin/rm -rf "$staged" "$workdir"
      exit 1
    fi
    if ! /bin/mv "$app" "$displaced"; then
      /bin/rm -rf "$staged" "$workdir"
      exit 1
    fi
    if ! /bin/mv "$staged" "$app"; then
      /bin/mv "$displaced" "$app" 2>/dev/null
      /bin/rm -rf "$staged" "$workdir"
      exit 1
    fi
    if ! "$open_tool" -n "$app" >/dev/null 2>&1; then
      /bin/rm -rf "$app" 2>/dev/null
      if /bin/mv "$displaced" "$app" 2>/dev/null; then
        "$open_tool" -n "$app" >/dev/null 2>&1 || true
      fi
      /bin/rm -rf "$workdir"
      exit 1
    fi
    /bin/rm -rf "$displaced" "$workdir"
    exit 0
    """
}

enum HostUpdateProcess {
    static func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
