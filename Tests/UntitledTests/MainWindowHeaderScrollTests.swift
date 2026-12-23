import AppKit
import SwiftUI
import Testing
@testable import UntitledCore
@testable import UntitledComposition
@testable import UntitledFeatureCapture
@testable import UntitledFeatureSharing
@testable import UntitledFeatureSpeech

@Suite("Main Window Header, Scroll & Transition", .serialized)
@MainActor
struct MainWindowHeaderScrollTests {
    private func makePermissions(authorized: Set<HostPermissionID> = []) -> HostPermissionCenter {
        let ids: [HostPermissionID] = [
            .screenRecording, .accessibility, .inputMonitoring, .camera, .microphone, .bluetooth, .systemProxy
        ]
        return HostPermissionCenter(drivers: ids.map { id in
            HostPermissionDriver(
                descriptor: HostPermissionDescriptor(id: id, title: id.rawValue, summary: "", symbol: "lock"),
                status: { authorized.contains(id) ? .authorized : .notGranted },
                request: {},
                openSettings: {}
            )
        })
    }

    private func makeStore(directory: URL) throws -> (AppModules, AppStore) {
        let capture = CaptureFeature(directory: directory, usesLiveHistory: false, usesLiveMouseRouting: false)
        let modules = AppModules(
            capture: capture,
            sharing: PeripheralSharingFeature(isolated: true)
        )
        let store = AppModules.makeStore(
            modules: modules,
            directory: directory,
            permissions: makePermissions(),
            ordinaryHotKeyDriver: .init { _, _ in {} }
        )
        return (modules, store)
    }

    private func findScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scroll = view as? NSScrollView { result.append(scroll) }
        for subview in view.subviews {
            result.append(contentsOf: findScrollViews(in: subview))
        }
        return result
    }

    private func isInsideScrollView(_ view: NSView?) -> Bool {
        var current = view
        while let node = current {
            if node is NSScrollView { return true }
            current = node.superview
        }
        return false
    }

    private func titlebarHeight(in root: NSView) -> CGFloat {
        for subview in root.subviews {
            if String(describing: type(of: subview)).contains("NSTitlebarContainerView") {
                return subview.frame.height
            }
        }
        return PanelLayout.pageHeaderHeight
    }

    private func mountInWindow<V: View>(_ view: V, size: CGSize = CGSize(width: 960, height: 660)) async throws -> (NSWindow, NSView) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let root = try #require(window.contentView?.superview)
        return (window, root)
    }

    @Test func captureTabsKeepScrollViewsBelowHeaderAndNeverBlockHeaderClicks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("header-scroll-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let (modules, store) = try makeStore(directory: dir)
        let capture = modules.capture.screenshots(in: store)
        // Populate history records so the History tab exercises PanelGalleryScroll without the old redundant title.
        let image = try #require(CaptureImage.context(width: 120, height: 90).makeImage())
        for _ in 0..<8 {
            try capture.storeImage(image)
        }

        struct CaptureShellHarness: View {
            let feature: CaptureFeature
            let initialPage: CaptureFeatureView.Page
            let store: AppStore

            var body: some View {
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        Color.clear
                            .frame(width: PanelLayout.floatingRailWidth + PanelLayout.floatingRailLeadingInset)
                        CaptureFeatureView(feature: feature, initialPage: initialPage)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .ignoresSafeArea(.all, edges: .top)
                    .environment(\.panelTopSafeAreaInset, proxy.safeAreaInsets.top)
                }
                .background { PanelSeamlessWindowChrome().allowsHitTesting(false) }
                .environmentObject(store)
            }
        }

        let headerProbeXs: [CGFloat] = [140, 210, 480, 555, 620, 690, 795, 895]
        let windowHeight: CGFloat = 660

        for page in CaptureFeatureView.Page.allCases {
            let (window, root) = try await mountInWindow(
                CaptureShellHarness(feature: modules.capture, initialPage: page, store: store)
            )
            defer { window.contentView = nil; window.close() }

            let minBodyTop = max(PanelLayout.pageHeaderHeight, titlebarHeight(in: root))
            let scrolls = findScrollViews(in: root)
            if page != .pins {
                #expect(!scrolls.isEmpty, "Expected a scroll view on Capture tab \(page.rawValue)")
            }

            for scroll in scrolls {
                let frameInRoot = scroll.convert(scroll.bounds, to: root)
                let topFromWindowTop = windowHeight - frameInRoot.maxY
                #expect(topFromWindowTop > minBodyTop, "Tab \(page.rawValue): scroll view top (\(topFromWindowTop)) must stay strictly below header/titlebar (\(minBodyTop))")
                #expect(scroll.contentInsets.top == 0, "Tab \(page.rawValue): scroll view must not absorb header inset (\(scroll.contentInsets.top))")
                #expect(scroll.contentView.clipsToBounds, "Tab \(page.rawValue): clip view must clip scrolled content")

                if let scroller = scroll.verticalScroller {
                    let scrollerTop = windowHeight - scroller.convert(scroller.bounds, to: root).maxY
                    #expect(scrollerTop > minBodyTop, "Tab \(page.rawValue): scrollbar top (\(scrollerTop)) must stay below header (\(minBodyTop))")
                }

                // Scroll downward and verify clipping & frame remain strictly below the header.
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
                scroll.reflectScrolledClipView(scroll.contentView)
                let scrolledTop = windowHeight - scroll.convert(scroll.bounds, to: root).maxY
                #expect(scrolledTop > minBodyTop, "Tab \(page.rawValue): scrolled scroll view must remain below header")
            }

            // Every point along the header centerline (y = 26pt from window top) must hit SwiftUI chrome, never NSScrollView.
            for x in headerProbeXs {
                let hit = root.hitTest(NSPoint(x: x, y: windowHeight - 26))
                #expect(!isInsideScrollView(hit), "Tab \(page.rawValue): header point x=\(x) was intercepted by NSScrollView")
            }
        }
    }

    @Test func mainWindowWorkspacesKeepScrollViewsBelowHeaderAndHeaderClickable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-scroll-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let (modules, store) = try makeStore(directory: dir)

        struct MainWindowHarness: View {
            @State var selection: WorkspaceDestination
            let modules: AppModules
            let store: AppStore
            let softwareUpdate: HostSoftwareUpdate

            var body: some View {
                MainWindowView(selection: $selection, modules: modules, softwareUpdate: softwareUpdate)
                    .environmentObject(store)
            }
        }

        let destinations: [WorkspaceDestination] = [
            .feature(.screenshot),
            .feature(.speech),
            .feature(.shortcuts),
            .permissions,
            .settings
        ]
        let windowHeight: CGFloat = 660

        for destination in destinations {
            let (window, root) = try await mountInWindow(
                MainWindowHarness(selection: destination, modules: modules, store: store,
                                  softwareUpdate: HostSoftwareUpdate())
            )
            defer { window.contentView = nil; window.close() }

            let minBodyTop = max(PanelLayout.pageHeaderHeight, titlebarHeight(in: root))
            for scroll in findScrollViews(in: root) {
                let topFromWindowTop = windowHeight - scroll.convert(scroll.bounds, to: root).maxY
                #expect(topFromWindowTop > minBodyTop, "Destination \(destination): scroll view top (\(topFromWindowTop)) overlaps header (\(minBodyTop))")
                #expect(scroll.contentInsets.top == 0, "Destination \(destination): unexpected scroll top inset \(scroll.contentInsets.top)")
            }

            for x in stride(from: 140.0, through: 900.0, by: 95.0) {
                let hit = root.hitTest(NSPoint(x: x, y: windowHeight - 26))
                #expect(!isInsideScrollView(hit), "Destination \(destination): header hit at x=\(x) intercepted by NSScrollView")
            }
        }
    }

    @Test func fadeIsDefaultAndLegacySlidePreferencesFallBackToFade() {
        #expect(PageTransitionStyle.allCases == [.fade, .instantRail, .none])
        #expect(PageTransitionStyle.fade.title == "淡入淡出")
        for legacy in ["verticalSlide", "horizontalPush", "springLift"] {
            #expect(PageTransitionStyle(rawValue: legacy) == nil)
        }

        let suiteName = "PageTransitionStyleFallback-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("verticalSlide", forKey: "pageTransitionStyle")
        let storage = AppStorage(wrappedValue: PageTransitionStyle.fade, "pageTransitionStyle", store: defaults)
        #expect(storage.wrappedValue == .fade)
    }

    @Test func historyTabOmitsRedundantHistoryTitleAndShowsInlineStatus() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("history-title-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let (modules, store) = try makeStore(directory: dir)
        let capture = modules.capture.screenshots(in: store)
        let image = try #require(CaptureImage.context(width: 120, height: 90).makeImage())
        try capture.storeImage(image)

        final class BoundsBox { var frames: [String: CGRect] = [:] }
        let observation = BoundsBox()
        let content = CaptureHistoryView(capture: capture, showSummary: true)
            .environment(\.pluginContentHasInsets, false)
            .environmentObject(store)
            .coordinateSpace(name: PanelLayout.coordinateSpace)
            .onPreferenceChange(PanelLayoutBoundsKey.self) { value in
                MainActor.assumeIsolated { observation.frames = value }
            }

        let (window, _) = try await mountInWindow(content)
        defer { window.contentView = nil; window.close() }

        let historyFrame = try #require(observation.frames["capture.history"])
        let galleryFrame = try #require(observation.frames["capture.history.gallery"])
        let summaryFrame = try #require(observation.frames["capture.history.summary"])

        // The gallery starts flush with the top of CaptureHistoryView (no redundant "历史记录" title row above it),
        // while the inline item count status sits inside the top day-heading row of the gallery.
        #expect(abs(galleryFrame.minY - historyFrame.minY) <= 4)
        #expect(summaryFrame.minY >= galleryFrame.minY && summaryFrame.maxY <= galleryFrame.minY + 40)
    }
}
