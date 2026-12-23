import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Testing
import UntitledCore
@testable import UntitledCore

@Suite(.serialized) @MainActor
struct HostSoftwareUpdateTests {
    @Test func onlyNewerVersionsWithCompatibleHostArchivesOfferDownloadPages() {
        let installed = HostInstalledVersion(version: "0.13.0", build: "46")
        #expect(installed.display == "0.13.0（46）")
        #expect(release("0.12.5").compare(to: installed) == .ahead)
        #expect(release("0.13.0").compare(to: installed) == .current)
        #expect(release("0.14.0").compare(to: installed) == .newer)
        #expect(release("0.12.5").downloadPage(for: installed) == nil)
        #expect(release("0.13.0").downloadPage(for: installed) == nil)
        #expect(release("0.14.0", archive: false).downloadPage(for: installed) == nil)
        #expect(release("0.14.0").downloadPage(for: installed) == release("0.14.0").pageURL)
        let development = HostInstalledVersion(version: "development", build: nil)
        #expect(release("0.14.0").compare(to: development) == .unknown)
        #expect(release("0.14.0").downloadPage(for: development) == nil)
    }

    @Test func sourceChecksPublicReleaseListWithoutCredentials() async throws {
        let probe = RequestProbe()
        let data = try payloadList([
            releaseObject(tag: "plugin-screenshot-v1.10.2", assets: [asset(name: "screenshot-1.10.2.zip", tag: "plugin-screenshot-v1.10.2")]),
            releaseObject(tag: "v0.14.0", prerelease: true),
            releaseObject(tag: "v0.5.3", prerelease: false),
        ])
        let client = HostUpdateClient(architecture: .arm64, loader: { request, limit in
            await probe.record(request, limit: limit)
            return .init(url: request.url!, status: 200, data: data)
        })
        guard case .release(let result) = try await client.check() else { Issue.record("Expected host release"); return }
        #expect(result.version == "0.14.0" && result.hasCompatibleArchive)
        let requests = await probe.requests
        #expect(requests.count == 1 && requests[0].url?.absoluteString == "https://api.github.com/repos/tietiezhi-1216/untitled/releases?per_page=100&page=1")
        #expect(requests[0].httpMethod == "GET")
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(requests[0].value(forHTTPHeaderField: "Cookie") == nil)
        #expect(requests[0].value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(requests[0].cachePolicy == .reloadIgnoringLocalCacheData && requests[0].timeoutInterval == 20)
        #expect(await probe.limits == [HostUpdateClient.maximumBytes])
    }

    @Test func invalidOriginsAndRedirectedMetadataFailClosed() async throws {
        let probe = RequestProbe()
        for value in ["http://github.com/owner/repo", "https://github.com.evil.example/owner/repo", "https://github.com/owner/repo?token=x",
                      "https://name:secret@github.com/owner/repo", "https://github.com/owner/repo/releases"] {
            let client = HostUpdateClient(repository: URL(string: value)!, loader: { request, limit in
                await probe.record(request, limit: limit)
                return .init(url: request.url!, status: 404, data: Data())
            })
            await #expect(throws: HostUpdateError.self) { try await client.check() }
        }
        #expect(await probe.requests.isEmpty)
        let data = try payload()
        let redirected = HostUpdateClient(loader: { _, _ in .init(url: URL(string: "https://example.com/releases")!, status: 200, data: data) })
        await #expect(throws: HostUpdateError.self) { try await redirected.check() }
        let mismatched = try payload(page: "https://github.com/another/repository/releases/tag/v0.14.0")
        await #expect(throws: HostUpdateError.self) { try await client(mismatched).check() }
    }

    @Test func versionComparisonIncludesPrereleasesIgnoresDraftsAndPluginsAndRejectsCorruptPayloads() async throws {
        // Selects highest numeric semantic version regardless of prerelease flag or array order.
        let ordered = try payloadList([
            releaseObject(tag: "v0.13.9", prerelease: false),
            releaseObject(tag: "plugin-speech-v9.9.9", assets: []),
            releaseObject(tag: "v0.14.1", draft: true),
            releaseObject(tag: "v0.14.0", prerelease: true),
            releaseObject(tag: "v0.9.2", prerelease: false),
        ])
        guard case .release(let picked) = try await client(ordered).check() else { Issue.record("Missing release"); return }
        #expect(picked.version == "0.14.0")

        // When only drafts, plugins, or non-three-part tags exist, report .unpublished.
        for emptyTag in ["v1.2", "v1.2.3-beta", "v01.2.3", "v1.2.3/other", "v9999999999999999999999999999999.2.3", "plugin-capture-v1.0.0"] {
            let data = try payload(tag: emptyTag)
            #expect(try await client(data).check() == .unpublished)
        }
        #expect(try await client(try payload(draft: true)).check() == .unpublished)
        #expect(try await client(try payloadList([])).check() == .unpublished)

        // Single prerelease IS returned normally.
        guard case .release(let pre) = try await client(try payload(tag: "v0.20.12", prerelease: true)).check() else {
            Issue.record("Expected prerelease to be surfaced"); return
        }
        #expect(pre.version == "0.20.12")

        // Malformed JSON, single-object instead of array, oversized payload, too many releases/assets still fail closed.
        let singleObject = try JSONSerialization.data(withJSONObject: releaseObject(tag: "v0.14.0"))
        for bad in [Data("not JSON".utf8), singleObject, Data(repeating: 65, count: HostUpdateClient.maximumBytes + 1)] {
            await #expect(throws: HostUpdateError.self) { try await client(bad).check() }
        }
        let tooManyReleases = try payloadList((0..<101).map { _ in releaseObject(tag: "plugin-x-v1.0.0") })
        await #expect(throws: HostUpdateError.self) { try await client(tooManyReleases).check() }
        let tooManyAssets = try payload(assets: (0..<257).map { _ in asset() })
        await #expect(throws: HostUpdateError.self) { try await client(tooManyAssets).check() }
    }

    @Test func checksLaterPagesBeforeChoosingAnUpdate() async throws {
        let probe = RequestProbe()
        let firstPage = try payloadList([releaseObject(tag: "v0.20.9")]
            + (0..<99).map { releaseObject(tag: "plugin-example-v1.0.\($0)") })
        let secondPage = try payloadList([
            releaseObject(tag: "0.20.10", assets: []),
            releaseObject(tag: "v0.20.10", prerelease: true),
        ])
        let client = HostUpdateClient(architecture: .arm64, loader: { request, limit in
            await probe.record(request, limit: limit)
            let isFirstPage = request.url?.query == "per_page=100&page=1"
            return .init(url: request.url!, status: 200, data: isFirstPage ? firstPage : secondPage)
        })
        guard case .release(let release) = try await client.check() else { Issue.record("Missing paginated release"); return }
        #expect(release.version == "0.20.10")
        #expect(release.downloadPage(for: .init(version: "0.20.9", build: nil))?.lastPathComponent == "v0.20.10")
        let queries = await probe.requests.map { $0.url?.query }
        #expect(queries == ["per_page=100&page=1", "per_page=100&page=2"])
        #expect(await probe.limits == [HostUpdateClient.maximumBytes, HostUpdateClient.maximumBytes - firstPage.count])
    }

    @Test func errorsAndAbsentReleasesAreNotReportedAsCurrent() async throws {
        #expect(try await client(Data(), status: 404).check() == .unpublished)
        for code in [403, 429, 500, 301] {
            await #expect(throws: HostUpdateError.self) { try await client(Data(), status: code).check() }
        }
    }

    @Test func archiveMatchingRequiresHostNameArchitectureUploadedStateAndSameReleaseSource() async throws {
        let cases: [([[String: Any]], Bool)] = [
            ([asset()], true),
            ([asset(name: "Untitled-macOS-universal-v0.14.0.dmg")], true),
            ([asset(name: "Untitled-macOS-x86_64-v0.14.0.zip")], false),
            ([asset(name: "peripheral-sharing-1.4.4.zip")], false),
            ([asset(name: "TietiezhiTools-macOS-arm64-v0.14.0.zip")], false),
            ([asset(state: "new")], false), ([asset(size: 0)], false),
            ([asset(url: "https://example.com/Untitled-macOS-arm64-v0.14.0.zip")], false),
            ([asset(url: "https://github.com/other/repo/releases/download/v0.14.0/Untitled-macOS-arm64-v0.14.0.zip")], false),
            ([], false)
        ]
        for (assets, expected) in cases {
            guard case .release(let release) = try await client(payload(assets: assets)).check() else { Issue.record("Missing release"); return }
            #expect(release.hasCompatibleArchive == expected)
        }
        let intel = try payload(assets: [asset(name: "Untitled-macOS-x86_64-v0.14.0.zip")])
        guard case .release(let release) = try await client(intel, architecture: .x86_64).check() else { Issue.record("Missing Intel release"); return }
        #expect(release.hasCompatibleArchive)
    }

    @Test func releaseNotesAreBoundedValidUTF8PlainText() async throws {
        let text = String(repeating: "a", count: 16_383) + "🐈" + String(repeating: "尾", count: 20_000)
        guard case .release(let release) = try await client(payload(notes: text)).check() else { Issue.record("Missing release"); return }
        #expect(release.notesTruncated && release.notes.utf8.count <= HostUpdateClient.maximumNoteBytes)
        #expect(!release.notes.contains("�") && release.notes == String(repeating: "a", count: 16_383))
    }

    @Test func releaseTitlesCannotBypassTheTextBudgetWithCombiningCharacters() async throws {
        let name = String(repeating: "e\u{301}", count: 4_000)
        guard case .release(let release) = try await client(payload(name: name)).check() else { Issue.record("Missing release"); return }
        #expect(release.title.utf8.count <= 320 && !release.title.contains("�"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_NETWORK_TEST"] == "1"))
    func publishedReleasesCanBeCheckedByVersionNumberWithoutDownloadingAnApplication() async throws {
        let report = try await HostUpdateClient().check()
        guard case .release(let release) = report else {
            Issue.record("Expected published host release"); return
        }
        let parsed = try #require(Version(release.version))
        let baseline = try #require(Version("0.20.11"))
        #expect(parsed >= baseline && release.pageURL.host == "github.com" && release.hasCompatibleArchive)
        print("Public host-update metadata: " + release.version)
    }

    @Test func checkingIsLazySingleFlightAndCancellationDrainsBeforeAnotherCheck() async throws {
        let checker = ControlledChecker()
        let model = HostSoftwareUpdate(installed: .init(version: "0.13.0", build: "46"), client: checker)
        #expect(await checker.calls == 0)
        #expect(!model.isChecking && model.report == nil && model.checkedAt == nil)
        model.check(); model.check()
        #expect(await wait { await checker.calls == 1 })
        #expect(model.isChecking)
        model.cancel(); #expect(model.isChecking && model.isCancelling && model.message == nil && model.checkedAt == nil)
        model.check(); #expect(await checker.calls == 1)
        await checker.finish(0, result: .success(.release(release("0.5.3"))))
        #expect(await wait { !model.isChecking && !model.isCancelling })
        #expect(model.report == nil && model.checkedAt == nil) // A cancelled late result is never published.
        model.check(); #expect(await wait { await checker.calls == 2 })
        let newer = HostUpdateReport.release(release("0.14.0"))
        await checker.finish(1, result: .success(newer))
        #expect(await wait { !model.isChecking && model.report == newer })
        let date = model.checkedAt
        #expect(model.message == nil)
        model.check(); #expect(await wait { await checker.calls == 3 })
        await checker.finish(2, result: .failure(URLError(.notConnectedToInternet)))
        #expect(await wait { !model.isChecking && model.message != nil })
        #expect(model.report == newer && model.checkedAt == date)
    }

    @Test func deinitDoesNotRetainAnUnfinishedCheckOrPublishLateResults() async throws {
        let checker = ControlledChecker()
        var model: HostSoftwareUpdate? = HostSoftwareUpdate(client: checker)
        weak var weakModel = model
        model?.check(); #expect(await wait { await checker.calls == 1 })
        model = nil
        #expect(weakModel == nil)
        await checker.finish(0, result: .success(.unpublished))
    }

    @Test func offscreenPaneHasNoAutomaticRequestsAndRendersBoundedNotes() async throws {
        let checker = ControlledChecker()
        let model = HostSoftwareUpdate(installed: .init(version: "0.13.0", build: "46"), client: checker)
        let view = NSHostingView(rootView: HostSoftwareUpdateView(update: model))
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 386)
        view.layoutSubtreeIfNeeded()
        #expect(await checker.calls == 0)
        model.check(); #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(release("0.14.0", notes: String(repeating: "更新内容\n", count: 150)))))
        #expect(await wait { !model.isChecking })
        try await Task.sleep(for: .milliseconds(30))
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
        #expect(await checker.calls == 1)
        if let path = ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_PREVIEW_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, appearanceName, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light), ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
                let preview = NSHostingView(rootView: HostSoftwareUpdateView(update: model).environment(\.colorScheme, scheme))
                let appearance = try #require(NSAppearance(named: appearanceName))
                preview.appearance = appearance; preview.frame = view.frame
                try await Task.sleep(for: .milliseconds(30))
                preview.layoutSubtreeIfNeeded()
                let rendered = try #require(preview.bitmapImageRepForCachingDisplay(in: preview.bounds))
                appearance.performAsCurrentDrawingAppearance { preview.cacheDisplay(in: preview.bounds, to: rendered) }
                try #require(rendered.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
            }
        }
        model.cancel()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_LOCAL_APP"] != nil))
    func installedDeveloperIDAppExposesAutomaticUpdateContext() throws {
        let path = try #require(ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_LOCAL_APP"])
        let bundle = try #require(Bundle(path: path))
        let availability = HostUpdateInstallContext.current(bundle: bundle)
        let context = try #require(availability.context, "\(availability.unavailableReason ?? "unavailable")")
        #expect(context.bundleIdentifier == HostInfo.bundleIdentifier)
        #expect(context.appURL.lastPathComponent == "Untitled.app")
        #expect(context.teamIdentifier.range(of: #"^[A-Za-z0-9]{10}$"#, options: .regularExpression) != nil)
        #expect(context.version == bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    }

    @Test func onDemandInstallationRequiresZipAndChecksumAssetsFromSameRelease() async throws {
        let zipName = "Untitled-macOS-arm64-v0.14.0.zip"
        let archive = asset(name: zipName, size: 123)
        let checksum = asset(name: HostUpdateClient.checksumAssetName, size: 99)
        let old = HostInstalledVersion(version: "0.13.0", build: "46")
        let report = try await client(try payload(assets: [archive, checksum])).check()
        guard case .release(let release) = report else { Issue.record("Missing release"); return }
        let package = try #require(release.installPackage(for: old))
        #expect(package.archive.name == zipName && package.archive.size == 123)
        #expect(package.checksum.name == HostUpdateClient.checksumAssetName && package.checksum.size == 99)
        #expect(package.archive.url.absoluteString
               == "https://github.com/tietiezhi-1216/untitled/releases/download/v0.14.0/\(zipName)")
        #expect(release.installPackage(for: .init(version: "0.14.0", build: nil)) == nil)

        let withoutChecksum = try #require(installRelease(try await client(try payload(assets: [archive])).check()))
        #expect(withoutChecksum.hasCompatibleArchive && withoutChecksum.installation == nil)

        for bad in [
            asset(name: HostUpdateClient.checksumAssetName, state: "new"),
            asset(name: HostUpdateClient.checksumAssetName, size: Int(HostUpdateClient.maximumChecksumBytes) + 1),
            asset(name: HostUpdateClient.checksumAssetName, url: "https://example.com/SHA256SUMS.txt"),
            asset(name: "OTHER.txt"),
        ] {
            let result = try #require(installRelease(try await client(try payload(assets: [archive, bad])).check()))
            #expect(result.hasCompatibleArchive && result.installation == nil)
        }
        let huge = asset(name: zipName, size: Int(HostUpdateClient.maximumArchiveBytes) + 1)
        let overLimit = try #require(installRelease(try await client(try payload(assets: [huge, checksum])).check()))
        #expect(overLimit.hasCompatibleArchive && overLimit.installation == nil)

        let dmg = asset(name: "Untitled-macOS-arm64-v0.14.0.dmg")
        let dmgRelease = try #require(installRelease(try await client(try payload(assets: [dmg, checksum])).check()))
        #expect(dmgRelease.hasCompatibleArchive && dmgRelease.installation == nil)

        let universal = asset(name: "Untitled-macOS-universal-v0.14.0.zip")
        let both = try #require(installRelease(try await client(try payload(assets: [universal, archive, checksum])).check()))
        #expect(both.installation?.archive.name == zipName)
        let x86Name = "Untitled-macOS-x86_64-v0.14.0.zip"
        let x86 = try #require(installRelease(try await client(
            try payload(assets: [archive, asset(name: x86Name), checksum]), architecture: .x86_64
        ).check()))
        #expect(x86.installation?.archive.name == x86Name)
    }

    @Test func preparerDownloadsChecksumArchiveExtractsAndValidatesBeforeReturning() async throws {
        let root = temporary(), downloaded = root.appendingPathComponent("downloads", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveData = Data(repeating: 0x41, count: 128)
        let archiveName = "Untitled-macOS-arm64-v0.14.0.zip"
        let checksumData = Data("\(sha256Hex(archiveData))  \(archiveName)\n".utf8)
        let installation = makeInstallation(archiveData: archiveData, checksumData: checksumData)
        let recorder = ProgressRecorder(), validator = StubValidator()
        let extractor = StubExtractor()
        let downloader = StubFileDownloader { asset, destination, progress in
            if asset.name == HostUpdateClient.checksumAssetName {
                try checksumData.write(to: destination)
            } else {
                progress(Int64(archiveData.count / 2), asset.size)
                try archiveData.write(to: destination)
                progress(asset.size, asset.size)
            }
        }
        let context = installContext(root: root)
        let preparer = HostUpdatePreparer(downloader: downloader, extractor: extractor, validator: validator, workingRoot: downloaded)
        let prepared = try await preparer.prepare(installation, version: "0.14.0", context: context) { recorder.record($0) }
        #expect(prepared.version == "0.14.0" && prepared.appURL.lastPathComponent == "Untitled.app")
        #expect(prepared.appURL.resolvingSymlinksInPath().path
            .hasPrefix(prepared.workDirectory.resolvingSymlinksInPath().path))
        #expect(validator.calls.count == 1 && validator.calls[0].version == "0.14.0" && validator.calls[0].context == context)
        #expect(extractor.archives.map(\.lastPathComponent) == [archiveName])
        let downloadNames = await downloader.calls.map(\.name)
        #expect(downloadNames == [HostUpdateClient.checksumAssetName, archiveName])
        let maxLimits = await downloader.calls.map(\.maximumBytes)
        #expect(maxLimits == [HostUpdateClient.maximumChecksumBytes, HostUpdateClient.maximumArchiveBytes])
        let phases = recorder.values.map(\.phase)
        #expect(phases.contains(.checksum) && phases.contains(.archive) && phases.contains(.verifying)
                && phases.contains(.extracting) && phases.contains(.validating))
        #expect(recorder.values.contains { $0.phase == .archive && $0.fraction == 0.5 })
        #expect(recorder.values.contains { $0.phase == .archive && $0.fraction == 1 })
        await preparer.discard(prepared)
        #expect(!FileManager.default.fileExists(atPath: prepared.workDirectory.path))
    }

    @Test func preparerFailsClosedForBadChecksumSizeExtractionOrSignatureAndCleansUp() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveData = Data(repeating: 0x42, count: 128)
        let archiveName = "Untitled-macOS-arm64-v0.14.0.zip"
        let goodChecksum = Data("\(sha256Hex(archiveData))  \(archiveName)\n".utf8)
        let context = installContext(root: root)

        func run(archive: Data = archiveData, checksum: Data, assetArchiveSize: Int64? = nil,
                 extractor: StubExtractor = StubExtractor(), validator: StubValidator = StubValidator()) async -> HostUpdateInstallError? {
            let installation = makeInstallation(archiveData: archive, checksumData: checksum, archiveAssetSize: assetArchiveSize)
            let downloader = StubFileDownloader { asset, destination, _ in
                if asset.name == HostUpdateClient.checksumAssetName { try checksum.write(to: destination) }
                else { try archive.write(to: destination) }
            }
            let preparer = HostUpdatePreparer(downloader: downloader, extractor: extractor, validator: validator,
                                              workingRoot: root.appendingPathComponent("work", isDirectory: true))
            do {
                _ = try await preparer.prepare(installation, version: "0.14.0", context: context) { _ in }
                Issue.record("Expected preparation failure")
                return nil
            } catch let error as HostUpdateInstallError {
                return error
            } catch {
                Issue.record("Unexpected error: \(error)")
                return nil
            }
        }

        #expect(await run(checksum: Data("\(String(repeating: "0", count: 64))  \(archiveName)\n".utf8)) == .checksumMismatch)
        #expect(await run(checksum: Data("two lines\n\(String(decoding: goodChecksum, as: UTF8.self))".utf8)) == .invalidChecksum)
        #expect(await run(archive: Data(repeating: 0x42, count: 64), checksum: goodChecksum, assetArchiveSize: 128) == .sizeMismatch)
        let failingExtractor = StubExtractor { _, _ in throw HostUpdateInstallError.extractionFailed }
        #expect(await run(checksum: goodChecksum, extractor: failingExtractor) == .extractionFailed)
        let failingValidator = StubValidator(failure: HostUpdateInstallError.signatureInvalid)
        #expect(await run(checksum: goodChecksum, validator: failingValidator) == .signatureInvalid)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("work").path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func validatorRejectsModifiedVersionAndUnsignedBundles() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Applications/Untitled.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let executable = macOS.appendingPathComponent("Untitled")
        try Data([0x00, 0x01]).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        func writeInfo(version: String, bundleID: String = HostInfo.bundleIdentifier) throws {
            let info: [String: Any] = [
                "CFBundleIdentifier": bundleID, "CFBundleExecutable": "Untitled",
                "CFBundleShortVersionString": version, "CFBundleVersion": "220",
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
        }
        let context = installContext(root: root)
        let validator = HostUpdateAppValidator(distributionCheck: { _ in })
        try writeInfo(version: "0.14.0")
        do {
            try validator.validate(appAt: app, version: "0.15.0", context: context)
            Issue.record("Expected version mismatch failure")
        } catch { #expect(error as? HostUpdateInstallError == .invalidPackage) }
        do {
            try validator.validate(appAt: app, version: "0.14.0", context: context)
            Issue.record("Expected unsigned bundle failure")
        } catch { #expect(error as? HostUpdateInstallError == .signatureInvalid) }
        try writeInfo(version: "0.14.0", bundleID: "com.example.other")
        do {
            try validator.validate(appAt: app, version: "0.14.0", context: context)
            Issue.record("Expected bundle identity failure")
        } catch { #expect(error as? HostUpdateInstallError == .invalidPackage) }
    }

    @Test func installFlowReportsProgressQuitsSchedulesAndTerminates() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = HostPreparedUpdate(version: "0.14.0", appURL: root.appendingPathComponent("work/Untitled.app"),
                                          workDirectory: root.appendingPathComponent("work"))
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true,
            progress: [.init(phase: .checksum, completedBytes: 0, totalBytes: 0),
                       .init(phase: .archive, completedBytes: 50, totalBytes: 100)])
        let installer = RecordingInstaller()
        let context = installContext(root: root)
        let model = HostSoftwareUpdate(installed: .init(version: "0.13.0", build: "46"), client: checker,
                                       preparer: preparer, installer: installer,
                                       installAvailability: .available(context))
        var quitCalls = 0, terminateCalls = 0, restoreCalls = 0
        model.prepareForQuit = { quitCalls += 1; return true }
        model.restoreAfterQuitFailed = { restoreCalls += 1 }
        model.terminateApplication = { terminateCalls += 1 }
        model.check()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { !model.isChecking })
        #expect(model.canInstallAutomatically && model.installUnavailableReason == nil)
        model.installUpdate()
        #expect(await wait { await preparer.calls.count == 1 })
        #expect(await wait { model.installState == .preparing(phase: .archive, fraction: 0.5) })
        #expect(model.installStatus == "正在下载更新… 50%" && model.installFraction == 0.5)
        await preparer.finish(.success(prepared))
        #expect(await wait { await installer.calls.count == 1 && terminateCalls == 1 })
        #expect(quitCalls == 1 && restoreCalls == 0 && model.installState == .installing)
        let call = try #require(await installer.calls.first)
        #expect(call.prepared == prepared && call.context == context)
        #expect(await preparer.discarded.isEmpty)
        #expect(await installer.cancelled.isEmpty)

        // Blocking quit or installer launch failure surfaces an error, cancels staging,
        // discards the prepared update and only asks to restore hotkeys if quit had succeeded.
        for (failure, expected) in [(false, "未执行更新"), (true, "无法写入")] {
            let retryChecker = ControlledChecker()
            let retryPrepared = HostPreparedUpdate(version: "0.14.0", appURL: root.appendingPathComponent("work2/Untitled.app"),
                                                   workDirectory: root.appendingPathComponent("work2"))
            let retryPreparer = InstallationPreparer(result: .success(retryPrepared), waitsForFinish: false, progress: [])
            let retryInstaller = RecordingInstaller(launchFailure: failure ? HostUpdateInstallError.installLocationUnavailable : nil)
            let retry = HostSoftwareUpdate(installed: .init(version: "0.13.0", build: "46"), client: retryChecker,
                                           preparer: retryPreparer, installer: retryInstaller,
                                           installAvailability: .available(context))
            var terminated = 0, restored = 0
            retry.prepareForQuit = { failure }
            retry.restoreAfterQuitFailed = { restored += 1 }
            retry.terminateApplication = { terminated += 1 }
            retry.check()
            #expect(await wait { await retryChecker.calls == 1 })
            await retryChecker.finish(0, result: .success(.release(installableRelease())))
            #expect(await wait { !retry.isChecking })
            retry.installUpdate()
            #expect(await wait { retry.installError != nil })
            #expect(retry.installError?.contains(expected) == true)
            #expect(retry.installState == .idle && terminated == 0 && !retry.isInstallingUpdate)
            #expect(await retryPreparer.discarded == [retryPrepared])
            #expect(await retryInstaller.cancelled.count == 1)
            #expect(restored == (failure ? 1 : 0))
            if !failure {
                #expect(await retryInstaller.calls.isEmpty)
            } else {
                #expect(await retryInstaller.calls.count == 1)
            }
        }
    }

    @Test func cancellingPreparationAbandonsDownloadWithoutStartingInstall() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let checker = ControlledChecker()
        let preparer = SleepingPreparer()
        let installer = RecordingInstaller()
        let model = HostSoftwareUpdate(installed: .init(version: "0.13.0", build: "46"), client: checker,
                                       preparer: preparer, installer: installer,
                                       installAvailability: .available(installContext(root: root)))
        var terminated = 0
        model.prepareForQuit = { true }
        model.terminateApplication = { terminated += 1 }
        model.check()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { !model.isChecking })
        model.installUpdate()
        #expect(await wait { await preparer.calls == 1 })
        model.cancelInstall()
        #expect(await wait { !model.isPreparingUpdate && !model.isCancellingInstall && model.installState == .idle })
        #expect(model.installError == nil && terminated == 0)
        #expect(await installer.calls.isEmpty)
        // Unavailable runtimes never start an in-app download.
        let unavailable = HostSoftwareUpdate(installed: .init(version: "0.13.0", build: "46"),
                                             client: ImmediateChecker(.release(installableRelease())),
                                             preparer: preparer, installer: installer,
                                             installAvailability: .unavailable("开发构建"))
        unavailable.check()
        #expect(await wait { unavailable.report != nil })
        unavailable.installUpdate()
        try await Task.sleep(for: .milliseconds(20))
        #expect(!unavailable.canInstallAutomatically && unavailable.installUnavailableReason == "开发构建")
        #expect(unavailable.installState == .idle && unavailable.installError == nil)
        #expect(await preparer.calls == 1)
    }

    @Test func installerStagesBackupAndCopyBeforeReplacement() throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let currentApp = root.appendingPathComponent("Applications/Untitled.app", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        let preparedApp = work.appendingPathComponent("extracted/Untitled.app", isDirectory: true)
        try FileManager.default.createDirectory(at: currentApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: preparedApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: currentApp.appendingPathComponent("Contents/marker"))
        try Data("new".utf8).write(to: preparedApp.appendingPathComponent("Contents/marker"))
        let context = installContext(root: root, version: "0.22.3")
        let prepared = HostPreparedUpdate(version: "0.23.0", appURL: preparedApp, workDirectory: work)
        let staging = try HostUpdateInstaller.stage(prepared, context: context)
        #expect(staging.stagedAppURL.deletingLastPathComponent().standardizedFileURL
                == currentApp.deletingLastPathComponent().standardizedFileURL)
        #expect(staging.displacedAppURL.deletingLastPathComponent().standardizedFileURL
                == currentApp.deletingLastPathComponent().standardizedFileURL)
        #expect(staging.backupURL.deletingLastPathComponent().standardizedFileURL
                == context.backupDirectory.standardizedFileURL)
        #expect(try Data(contentsOf: staging.backupURL.appendingPathComponent("Contents/marker")) == Data("old".utf8))
        #expect(try Data(contentsOf: staging.stagedAppURL.appendingPathComponent("Contents/marker")) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: staging.displacedAppURL.path))
    }

    @Test func installerHelperSwapsWithBackupRollsBackAndCleansWorkDirectory() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        func makeFixture(_ name: String) throws -> (context: HostUpdateInstallContext, prepared: HostPreparedUpdate, currentApp: URL) {
            let base = root.appendingPathComponent(name, isDirectory: true)
            let current = base.appendingPathComponent("Applications/Untitled.app", isDirectory: true)
            let work = base.appendingPathComponent("work", isDirectory: true)
            let preparedApp = work.appendingPathComponent("extracted/Untitled.app", isDirectory: true)
            try FileManager.default.createDirectory(at: current.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: preparedApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try Data("old".utf8).write(to: current.appendingPathComponent("Contents/old"))
            try Data("new".utf8).write(to: preparedApp.appendingPathComponent("Contents/new"))
            return (installContext(root: base, version: "0.22.3"),
                    HostPreparedUpdate(version: "0.23.0", appURL: preparedApp, workDirectory: work), current)
        }

        let success = try makeFixture("success")
        let installer = HostUpdateInstaller(parentPID: 999_999, openTool: "/usr/bin/true")
        let successStaging = try await installer.stage(success.prepared, context: success.context)
        try await installer.launch(successStaging, context: success.context)
        try await waitUntil {
            FileManager.default.fileExists(atPath: success.currentApp.appendingPathComponent("Contents/new").path)
                && !FileManager.default.fileExists(atPath: success.prepared.workDirectory.path)
        }
        #expect(!FileManager.default.fileExists(atPath: success.currentApp.appendingPathComponent("Contents/old").path))
        #expect(try Data(contentsOf: success.currentApp.appendingPathComponent("Contents/new")) == Data("new".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: success.currentApp.deletingLastPathComponent().path) == ["Untitled.app"])
        let backups = try FileManager.default.contentsOfDirectory(atPath: success.context.backupDirectory.path)
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: success.context.backupDirectory.appendingPathComponent(backups[0])
            .appendingPathComponent("Contents/old")) == Data("old".utf8))

        let rollback = try makeFixture("rollback")
        let failing = HostUpdateInstaller(parentPID: 999_999, openTool: "/usr/bin/false")
        let rollbackStaging = try await failing.stage(rollback.prepared, context: rollback.context)
        try await failing.launch(rollbackStaging, context: rollback.context)
        try await waitUntil { !FileManager.default.fileExists(atPath: rollback.prepared.workDirectory.path) }
        #expect(FileManager.default.fileExists(atPath: rollback.currentApp.appendingPathComponent("Contents/old").path))
        #expect(!FileManager.default.fileExists(atPath: rollback.currentApp.appendingPathComponent("Contents/new").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: rollback.currentApp.deletingLastPathComponent().path) == ["Untitled.app"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: rollback.context.backupDirectory.path).count == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_DOWNLOAD_TEST"] == "1"), .timeLimit(.minutes(5)))
    func publishedHostReleaseDownloadsVerifiesAndValidatesWithoutInstalling() async throws {
        let report = try await HostUpdateClient().check()
        guard case .release(let release) = report, let installation = release.installation else {
            Issue.record("Expected a published release with ZIP and SHA256SUMS.txt"); return
        }
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = HostUpdateInstallContext(
            appURL: root.appendingPathComponent("Applications/Untitled.app"),
            bundleIdentifier: HostInfo.bundleIdentifier,
            teamIdentifier: ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_TEAM_ID"] ?? "LQ97GA8LY8",
            version: "0.0.0",
            backupDirectory: root.appendingPathComponent("Backups")
        )
        let recorder = ProgressRecorder()
        let preparer = HostUpdatePreparer(workingRoot: root.appendingPathComponent("work", isDirectory: true))
        let prepared = try await preparer.prepare(installation, version: release.version, context: context) { recorder.record($0) }
        defer { try? FileManager.default.removeItem(at: prepared.workDirectory) }
        let infoData = try Data(contentsOf: prepared.appURL.appendingPathComponent("Contents/Info.plist"))
        let info = try #require(try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any])
        #expect(info["CFBundleIdentifier"] as? String == HostInfo.bundleIdentifier)
        #expect(info["CFBundleShortVersionString"] as? String == release.version)
        #expect(recorder.values.contains { $0.phase == .archive && $0.fraction == 1 })
        #expect(recorder.values.contains { $0.phase == .validating })
        print("Verified public host release download and signature: \(release.version)")
    }

    @Test func backgroundUpdatesCheckAutomaticallyDownloadAndInstallOnlyAfterOneClick() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = HostPreparedUpdate(
            version: "0.14.0",
            appURL: root.appendingPathComponent("work/Untitled.app"),
            workDirectory: root.appendingPathComponent("work")
        )
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true, progress: [
            .init(phase: .checksum, completedBytes: 0, totalBytes: 0),
            .init(phase: .archive, completedBytes: 50, totalBytes: 100),
        ])
        let installer = RecordingInstaller()
        let context = installContext(root: root)
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: installer, installAvailability: .available(context)
        )
        var quitCalls = 0, terminateCalls = 0
        model.prepareForQuit = { quitCalls += 1; return true }
        model.terminateApplication = { terminateCalls += 1 }

        model.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        #expect(model.isChecking)
        #expect(!model.hasUpdatePrompt)

        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer.calls.count == 1 })
        #expect(await wait { model.installState == .preparing(phase: .archive, fraction: 0.5) })
        #expect(model.preparedVersion == nil && model.hasUpdatePrompt)
        #expect(await installer.calls.isEmpty && terminateCalls == 0 && quitCalls == 0)

        await preparer.finish(.success(prepared))
        #expect(await wait { model.preparedVersion == "0.14.0" && model.installState == .idle })
        #expect(model.installStatus == nil && model.installError == nil && model.isUpdatePrepared)
        #expect(await installer.calls.isEmpty && terminateCalls == 0 && quitCalls == 0)

        // One click installs the already prepared update without downloading again.
        model.installUpdate()
        #expect(await wait { await installer.calls.count == 1 && terminateCalls == 1 })
        #expect(quitCalls == 1)
        #expect(await preparer.calls.count == 1)
        let call = try #require(await installer.calls.first)
        #expect(call.prepared == prepared && call.context == context)
        #expect(model.preparedVersion == nil && model.installState == .installing)
        #expect(await preparer.discarded.isEmpty)
        model.prepareForTermination()
        #expect(model.installState == .installing)
    }

    @Test func manualCheckKeepsExplicitDownloadAndInstallClick() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = HostPreparedUpdate(
            version: "0.14.0",
            appURL: root.appendingPathComponent("work/Untitled.app"),
            workDirectory: root.appendingPathComponent("work")
        )
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true, progress: [])
        let installer = RecordingInstaller()
        let context = installContext(root: root)
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: installer, installAvailability: .available(context)
        )
        var quitCalls = 0, terminateCalls = 0
        model.prepareForQuit = { quitCalls += 1; return true }
        model.terminateApplication = { terminateCalls += 1 }

        model.check()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { !model.isChecking && model.report != nil })
        #expect(model.preparedVersion == nil && model.installState == .idle && model.hasUpdatePrompt)
        #expect(await preparer.calls.isEmpty)

        model.installUpdate()
        #expect(await wait { await preparer.calls.count == 1 })
        #expect(await wait { model.installState == .preparing(phase: .checksum, fraction: nil) })
        await preparer.finish(.success(prepared))
        #expect(await wait { await installer.calls.count == 1 && terminateCalls == 1 })
        #expect(quitCalls == 1 && model.installState == .installing)
        #expect(await preparer.discarded.isEmpty)
    }

    @Test func backgroundUpdateLoopUsesConfiguredIntervalAndDoesNotStartOnUnavailableRuntime() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let interval = Duration.seconds(1234)
        let durations = DurationRecorder()
        struct StopLoop: Error {}
        let checker = ControlledChecker()
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            installAvailability: .available(installContext(root: root)),
            backgroundCheckInterval: interval
        ) { duration in
            await durations.record(duration)
            throw StopLoop()
        }
        model.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        #expect(model.isChecking)
        await checker.finish(0, result: .success(.unpublished))
        #expect(await wait { await durations.values == [interval] })
        #expect(!model.isChecking && model.report == .unpublished)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await checker.calls == 1)

        let unavailableChecker = ControlledChecker()
        let unavailable = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: unavailableChecker,
            installAvailability: .unavailable("开发构建")
        )
        unavailable.startBackgroundUpdates()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await unavailableChecker.calls == 0)
        #expect(!unavailable.isChecking && unavailable.report == nil && !unavailable.hasUpdatePrompt)
    }

    @Test func backgroundPreparationFailureOffersRetryAndRetryInstalls() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = HostPreparedUpdate(
            version: "0.14.0",
            appURL: root.appendingPathComponent("work/Untitled.app"),
            workDirectory: root.appendingPathComponent("work")
        )
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true, progress: [])
        let installer = RecordingInstaller()
        let context = installContext(root: root)
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: installer, installAvailability: .available(context)
        )
        var quitCalls = 0, terminateCalls = 0
        model.prepareForQuit = { quitCalls += 1; return true }
        model.terminateApplication = { terminateCalls += 1 }

        model.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer.calls.count == 1 })
        await preparer.finish(.failure(HostUpdateInstallError.downloadFailed))
        #expect(await wait { model.installState == .idle && model.installError != nil })
        #expect(model.preparedVersion == nil && model.hasUpdatePrompt)
        #expect(await installer.calls.isEmpty && terminateCalls == 0 && quitCalls == 0)

        model.installUpdate()
        #expect(await wait { await preparer.calls.count == 2 })
        #expect(model.installError == nil && model.installState == .preparing(phase: .checksum, fraction: nil))
        await preparer.finish(.success(prepared))
        #expect(await wait { await installer.calls.count == 1 && terminateCalls == 1 })
        #expect(quitCalls == 1 && model.installState == .installing)
    }

    @Test func cancelingBackgroundPreparationCleansUpWithoutInstallingOrError() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let checker = ControlledChecker()
        let preparer = SleepingPreparer()
        let installer = RecordingInstaller()
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: installer,
            installAvailability: .available(installContext(root: root))
        )
        var terminateCalls = 0
        model.terminateApplication = { terminateCalls += 1 }
        model.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer.calls == 1 })
        #expect(await wait { model.installState == .preparing(phase: .archive, fraction: 0.5) })
        model.cancelInstall()
        #expect(model.isCancellingInstall)
        #expect(await wait { !model.isPreparingUpdate && !model.isCancellingInstall && model.installState == .idle })
        #expect(model.installError == nil && model.preparedVersion == nil)
        #expect(await installer.calls.isEmpty && terminateCalls == 0)
        #expect(model.hasUpdatePrompt)
    }

    @Test func newerCheckReportDiscardsPreparedUpdateWhileSameReportKeepsIt() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = HostPreparedUpdate(
            version: "0.14.0",
            appURL: root.appendingPathComponent("work/Untitled.app"),
            workDirectory: root.appendingPathComponent("work")
        )
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true, progress: [])
        let installer = RecordingInstaller()
        let context = installContext(root: root)
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: installer, installAvailability: .available(context)
        )

        model.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer.calls.count == 1 })
        await preparer.finish(.success(prepared))
        #expect(await wait { model.preparedVersion == "0.14.0" && model.installState == .idle })

        model.check()
        #expect(await wait { await checker.calls == 2 })
        await checker.finish(1, result: .success(.release(installableRelease())))
        #expect(await wait { !model.isChecking })
        #expect(model.preparedVersion == "0.14.0")
        #expect(await preparer.discarded.isEmpty)

        model.check()
        #expect(await wait { await checker.calls == 3 })
        await checker.finish(2, result: .success(.release(installableRelease("0.15.0"))))
        #expect(await wait { !model.isChecking && model.preparedVersion == nil })
        #expect(await wait { await preparer.discarded == [prepared] })
        #expect(model.installState == .idle && model.installError == nil)
        #expect(await installer.calls.isEmpty)
    }

    @Test func terminationCleanupRemovesPreparedUpdateAndDeinitHasNoRetainCycle() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work.appendingPathComponent("extracted/Untitled.app"), withIntermediateDirectories: true)
        try Data([0x01]).write(to: work.appendingPathComponent("marker"))
        let prepared = HostPreparedUpdate(
            version: "0.14.0",
            appURL: work.appendingPathComponent("extracted/Untitled.app"),
            workDirectory: work
        )
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true, progress: [])
        let installer = RecordingInstaller()
        let context = installContext(root: root)

        var model: HostSoftwareUpdate? = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: installer, installAvailability: .available(context)
        )
        weak var weakModel = model
        model?.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer.calls.count == 1 })
        await preparer.finish(.success(prepared))
        #expect(await wait { model?.preparedVersion == "0.14.0" })
        #expect(FileManager.default.fileExists(atPath: work.path))

        model = nil
        #expect(weakModel == nil)
        #expect(!FileManager.default.fileExists(atPath: work.path))
        #expect(await preparer.discarded.isEmpty)

        let work2 = root.appendingPathComponent("work2", isDirectory: true)
        try FileManager.default.createDirectory(at: work2.appendingPathComponent("extracted/Untitled.app"), withIntermediateDirectories: true)
        let prepared2 = HostPreparedUpdate(
            version: "0.14.0",
            appURL: work2.appendingPathComponent("extracted/Untitled.app"),
            workDirectory: work2
        )
        let checker2 = ControlledChecker()
        let preparer2 = InstallationPreparer(result: .success(prepared2), waitsForFinish: true, progress: [])
        let model2 = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker2,
            preparer: preparer2, installer: installer, installAvailability: .available(context)
        )
        model2.startBackgroundUpdates()
        #expect(await wait { await checker2.calls == 1 })
        await checker2.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer2.calls.count == 1 })
        await preparer2.finish(.success(prepared2))
        #expect(await wait { model2.preparedVersion == "0.14.0" })
        #expect(FileManager.default.fileExists(atPath: work2.path))
        model2.prepareForTermination()
        #expect(model2.preparedVersion == nil)
        #expect(!FileManager.default.fileExists(atPath: work2.path))
        #expect(!model2.isChecking && !model2.isPreparingUpdate)
    }

    @Test func updatePromptBarRendersForAvailableAndPreparedUpdates() async throws {
        let root = temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = HostPreparedUpdate(
            version: "0.14.0",
            appURL: root.appendingPathComponent("work/Untitled.app"),
            workDirectory: root.appendingPathComponent("work")
        )
        let checker = ControlledChecker()
        let preparer = InstallationPreparer(result: .success(prepared), waitsForFinish: true, progress: [])
        let model = HostSoftwareUpdate(
            installed: .init(version: "0.13.0", build: "46"), client: checker,
            preparer: preparer, installer: RecordingInstaller(),
            installAvailability: .available(installContext(root: root))
        )
        model.startBackgroundUpdates()
        #expect(await wait { await checker.calls == 1 })
        await checker.finish(0, result: .success(.release(installableRelease())))
        #expect(await wait { await preparer.calls.count == 1 })
        await preparer.finish(.success(prepared))
        #expect(await wait { model.preparedVersion == "0.14.0" })

        let view = NSHostingView(rootView: HostUpdatePrompt(update: model).frame(width: 430))
        view.frame = CGRect(x: 0, y: 0, width: 430, height: 80)
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        #expect(fitting.height > 0 && fitting.width > 0)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
        if let path = ProcessInfo.processInfo.environment["UNTITLED_HOST_UPDATE_PREVIEW_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, appearanceName, scheme) in [("prompt-ready-light", NSAppearance.Name.aqua, ColorScheme.light),
                                                   ("prompt-ready-dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
                let preview = NSHostingView(rootView: HostUpdatePrompt(update: model)
                    .frame(width: 430).environment(\.colorScheme, scheme))
                let appearance = try #require(NSAppearance(named: appearanceName))
                preview.appearance = appearance
                preview.frame = CGRect(x: 0, y: 0, width: 430, height: 80)
                try await Task.sleep(for: .milliseconds(30))
                preview.layoutSubtreeIfNeeded()
                let rendered = try #require(preview.bitmapImageRepForCachingDisplay(in: preview.bounds))
                appearance.performAsCurrentDrawingAppearance { preview.cacheDisplay(in: preview.bounds, to: rendered) }
                try #require(rendered.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
            }
        }
    }

    private func release(_ version: String, archive: Bool = true, notes: String = "Changes",
                         installation: HostUpdateInstallation? = nil) -> HostSoftwareRelease {
        .init(version: version, title: version, notes: notes, notesTruncated: false, publishedAt: nil,
              pageURL: HostInfo.repository.appendingPathComponent("releases/tag/v" + version),
              hasCompatibleArchive: archive, installation: installation)
    }
    private func installableRelease(_ version: String = "0.14.0") -> HostSoftwareRelease {
        let archiveName = "Untitled-macOS-arm64-v\(version).zip"
        let installation = HostUpdateInstallation(
            archive: HostUpdateAsset(
                name: archiveName,
                url: URL(string: "https://github.com/tietiezhi-1216/untitled/releases/download/v\(version)/\(archiveName)")!,
                size: 123
            ),
            checksum: HostUpdateAsset(
                name: HostUpdateClient.checksumAssetName,
                url: URL(string: "https://github.com/tietiezhi-1216/untitled/releases/download/v\(version)/SHA256SUMS.txt")!,
                size: 99
            )
        )
        return release(version, installation: installation)
    }
    private func installRelease(_ report: HostUpdateReport) -> HostSoftwareRelease? {
        guard case .release(let release) = report else { return nil }
        return release
    }
    private func makeInstallation(archiveData: Data, checksumData: Data, archiveAssetSize: Int64? = nil,
                                  version: String = "0.14.0") -> HostUpdateInstallation {
        let archiveName = "Untitled-macOS-arm64-v\(version).zip"
        return HostUpdateInstallation(
            archive: HostUpdateAsset(
                name: archiveName,
                url: URL(string: "https://github.com/tietiezhi-1216/untitled/releases/download/v\(version)/\(archiveName)")!,
                size: archiveAssetSize ?? Int64(archiveData.count)
            ),
            checksum: HostUpdateAsset(
                name: HostUpdateClient.checksumAssetName,
                url: URL(string: "https://github.com/tietiezhi-1216/untitled/releases/download/v\(version)/SHA256SUMS.txt")!,
                size: Int64(checksumData.count)
            )
        )
    }
    private func installContext(root: URL, version: String = "0.13.0") -> HostUpdateInstallContext {
        HostUpdateInstallContext(
            appURL: root.appendingPathComponent("Applications/Untitled.app", isDirectory: true),
            bundleIdentifier: HostInfo.bundleIdentifier,
            teamIdentifier: "LQ97GA8LY8",
            version: version,
            backupDirectory: root.appendingPathComponent("Backups", isDirectory: true)
        )
    }
    private func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func asset(name: String = "Untitled-macOS-arm64-v0.14.0.zip", state: String = "uploaded", size: Int = 123,
                       tag: String = "v0.14.0", url: String? = nil) -> [String: Any] {
        ["name": name, "state": state, "size": size,
         "browser_download_url": url ?? "https://github.com/tietiezhi-1216/untitled/releases/download/\(tag)/\(name)"]
    }
    private func releaseObject(tag: String = "v0.14.0", draft: Bool = false, prerelease: Bool = false, page: String? = nil,
                               notes: String = "# Changes\n\n- Update", assets: [[String: Any]]? = nil, name: String = "Release") -> [String: Any] {
        let defaultAssetName = "Untitled-macOS-arm64-\(tag).zip"
        return ["tag_name": tag, "name": name, "body": notes,
                "published_at": "2026-11-10T05:52:55Z", "html_url": page ?? "https://github.com/tietiezhi-1216/untitled/releases/tag/\(tag)",
                "draft": draft, "prerelease": prerelease,
                "assets": assets ?? [asset(name: defaultAssetName, tag: tag)]]
    }
    private func payload(tag: String = "v0.14.0", draft: Bool = false, prerelease: Bool = false, page: String? = nil,
                         notes: String = "# Changes\n\n- Update", assets: [[String: Any]]? = nil, name: String = "Release") throws -> Data {
        try payloadList([releaseObject(tag: tag, draft: draft, prerelease: prerelease, page: page, notes: notes, assets: assets, name: name)])
    }
    private func payloadList(_ items: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: items)
    }
    private func client(_ data: Data, status: Int = 200, architecture: HostUpdateArchitecture = .arm64) -> HostUpdateClient {
        HostUpdateClient(architecture: architecture, loader: { request, _ in .init(url: request.url!, status: status, data: data) })
    }
    private func wait(_ predicate: () async -> Bool) async -> Bool {
        for _ in 0..<300 {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
    private func waitUntil(_ condition: () -> Bool, timeoutIterations: Int = 300) async throws {
        for _ in 0..<timeoutIterations {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw PluginError.invalid("等待更新夹具超时。")
    }
    private actor RequestProbe {
        var requests: [URLRequest] = []
        var limits: [Int] = []
        func record(_ request: URLRequest, limit: Int) { requests.append(request); limits.append(limit) }
    }
    private actor DurationRecorder {
        private(set) var values: [Duration] = []
        func record(_ duration: Duration) { values.append(duration) }
    }
    private actor ControlledChecker: HostUpdateChecking {
        private var pending: [CheckedContinuation<HostUpdateReport, any Error>?] = []
        var calls: Int { pending.count }
        func check() async throws -> HostUpdateReport {
            try await withCheckedThrowingContinuation { pending.append($0) }
        }
        func finish(_ index: Int, result: Result<HostUpdateReport, any Error>) {
            pending[index]?.resume(with: result); pending[index] = nil
        }
    }
    private actor ImmediateChecker: HostUpdateChecking {
        let report: HostUpdateReport
        init(_ report: HostUpdateReport) { self.report = report }
        func check() async throws -> HostUpdateReport { report }
    }
    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [HostUpdatePreparationProgress] = []
        func record(_ value: HostUpdatePreparationProgress) {
            lock.lock(); stored.append(value); lock.unlock()
        }
        var values: [HostUpdatePreparationProgress] {
            lock.lock(); defer { lock.unlock() }; return stored
        }
    }
    private actor StubFileDownloader: HostUpdateFileDownloading {
        struct Call: Sendable {
            let name: String
            let destination: URL
            let maximumBytes: Int64
        }
        private(set) var calls: [Call] = []
        let handler: @Sendable (HostUpdateAsset, URL, @escaping @Sendable (Int64, Int64) -> Void) async throws -> Void

        init(handler: @escaping @Sendable (HostUpdateAsset, URL, @escaping @Sendable (Int64, Int64) -> Void) async throws -> Void) {
            self.handler = handler
        }
        func download(_ asset: HostUpdateAsset, to destination: URL, maximumBytes: Int64,
                      progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
            calls.append(Call(name: asset.name, destination: destination, maximumBytes: maximumBytes))
            try await handler(asset, destination, progress)
        }
    }
    private final class StubExtractor: HostUpdateArchiveExtracting, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URL] = []
        private let handler: @Sendable (URL, URL) throws -> Void

        init(handler: @escaping @Sendable (URL, URL) throws -> Void = { _, directory in
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("Untitled.app"),
                                                    withIntermediateDirectories: true)
        }) {
            self.handler = handler
        }
        func extract(archive: URL, to directory: URL) throws {
            lock.lock(); stored.append(archive); lock.unlock()
            try handler(archive, directory)
        }
        var archives: [URL] {
            lock.lock(); defer { lock.unlock() }; return stored
        }
    }
    private final class StubValidator: HostUpdateAppValidating, @unchecked Sendable {
        struct Call: Sendable {
            let appURL: URL
            let version: String
            let context: HostUpdateInstallContext
        }
        private let lock = NSLock()
        private var stored: [Call] = []
        private let failure: Error?

        init(failure: Error? = nil) {
            self.failure = failure
        }
        func validate(appAt appURL: URL, version: String, context: HostUpdateInstallContext) throws {
            lock.lock(); stored.append(Call(appURL: appURL, version: version, context: context)); lock.unlock()
            if let failure { throw failure }
        }
        var calls: [Call] {
            lock.lock(); defer { lock.unlock() }; return stored
        }
    }
    private actor InstallationPreparer: HostUpdatePreparing {
        struct Call: Sendable {
            let installation: HostUpdateInstallation
            let version: String
            let context: HostUpdateInstallContext
        }
        private(set) var calls: [Call] = []
        private(set) var discarded: [HostPreparedUpdate] = []
        private let result: Result<HostPreparedUpdate, Error>
        private let waitsForFinish: Bool
        private let steps: [HostUpdatePreparationProgress]
        private var waiters: [CheckedContinuation<HostPreparedUpdate, Error>] = []
        private var outcome: Result<HostPreparedUpdate, Error>?

        init(result: Result<HostPreparedUpdate, Error>, waitsForFinish: Bool, progress: [HostUpdatePreparationProgress]) {
            self.result = result
            self.waitsForFinish = waitsForFinish
            self.steps = progress
            self.outcome = result
        }
        func prepare(_ installation: HostUpdateInstallation, version: String, context: HostUpdateInstallContext,
                     progress: @escaping @Sendable (HostUpdatePreparationProgress) -> Void) async throws -> HostPreparedUpdate {
            calls.append(Call(installation: installation, version: version, context: context))
            for step in steps { progress(step) }
            if waitsForFinish {
                outcome = nil
                return try await withCheckedThrowingContinuation { waiters.append($0) }
            }
            return try result.get()
        }
        func finish(_ value: Result<HostPreparedUpdate, Error>) {
            outcome = value
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume(with: value) }
        }
        func discard(_ prepared: HostPreparedUpdate) async {
            discarded.append(prepared)
        }
    }
    private actor RecordingInstaller: HostUpdateInstalling {
        struct Call: Sendable {
            let prepared: HostPreparedUpdate
            let context: HostUpdateInstallContext
            let staging: HostUpdateInstallStaging
        }
        private(set) var calls: [Call] = []
        private(set) var staged: [HostPreparedUpdate] = []
        private(set) var cancelled: [HostUpdateInstallStaging] = []
        private let stageFailure: Error?
        private let launchFailure: Error?
        private var lastPrepared: HostPreparedUpdate?

        init(stageFailure: Error? = nil, launchFailure: Error? = nil) {
            self.stageFailure = stageFailure
            self.launchFailure = launchFailure
        }
        func stage(_ prepared: HostPreparedUpdate, context: HostUpdateInstallContext) async throws -> HostUpdateInstallStaging {
            if let stageFailure { throw stageFailure }
            staged.append(prepared)
            lastPrepared = prepared
            let token = UUID().uuidString
            return HostUpdateInstallStaging(
                stagedAppURL: URL(fileURLWithPath: "/private/tmp/staged-\(token).app"),
                displacedAppURL: URL(fileURLWithPath: "/private/tmp/displaced-\(token).app"),
                backupURL: URL(fileURLWithPath: "/private/tmp/backup-\(token).app"),
                workDirectory: prepared.workDirectory
            )
        }
        func launch(_ staging: HostUpdateInstallStaging, context: HostUpdateInstallContext) async throws {
            if let prepared = lastPrepared {
                calls.append(Call(prepared: prepared, context: context, staging: staging))
            }
            if let launchFailure { throw launchFailure }
        }
        func cancel(_ staging: HostUpdateInstallStaging) async {
            cancelled.append(staging)
        }
    }
    private actor SleepingPreparer: HostUpdatePreparing {
        private(set) var calls = 0
        func prepare(_ installation: HostUpdateInstallation, version: String, context: HostUpdateInstallContext,
                     progress: @escaping @Sendable (HostUpdatePreparationProgress) -> Void) async throws -> HostPreparedUpdate {
            calls += 1
            progress(.init(phase: .archive, completedBytes: 50, totalBytes: 100))
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        func discard(_ prepared: HostPreparedUpdate) async {}
    }
}
