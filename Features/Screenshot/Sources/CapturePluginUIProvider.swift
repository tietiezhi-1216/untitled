import SwiftUI
import UntitledCore

package struct CaptureFeatureView: View {
    let feature: CaptureFeature
    @EnvironmentObject private var store: AppStore
    @ViewState private var page: Page

    enum Page: String, CaseIterable {
        case history = "历史记录"
        case pins = "贴图"
        case shortcuts = "快捷键"
        case options = "偏好设置"
    }

    package init(feature: CaptureFeature) {
        self.feature = feature
        self._page = ViewState(wrappedValue: .history)
    }

    init(feature: CaptureFeature, initialPage: Page) {
        self.feature = feature
        self._page = ViewState(wrappedValue: initialPage)
    }

    package var body: some View {
        let capture = feature.screenshots(in: store)
        FeaturePageScaffold {
            FeaturePageHeader(
                title: FeatureID.screenshot.title,
                summary: FeatureID.screenshot.subtitle,
                selection: $page
            ) {
                Button {
                    Task {
                        do { try await feature.perform(.captureRegion, in: store) }
                        catch { store.handleExecutionError(error) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "viewfinder")
                        Text("区域截图")
                    }
                }
                .panelGlassCapsuleButton(prominent: true)
                .disabled(!store.isEnabled(.screenshot) || capture.busy)

                Button {
                    Task {
                        do { try await feature.perform(.captureRecording, in: store) }
                        catch { store.handleExecutionError(error) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: capture.isRecording ? "stop.circle.fill" : "record.circle.fill")
                            .foregroundStyle(.red)
                        Text(capture.isRecording ? "停止录屏" : "录屏")
                    }
                }
                .panelGlassCapsuleButton()
                .disabled(!store.isEnabled(.screenshot) || (capture.busy && !capture.isRecording))
            }
        } content: {
            FeatureTabContent(page: page) { activePage in
                switch activePage {
                case .history:
                    CaptureHistoryView(capture: capture, showSummary: true)
                        .environment(\.pluginContentHasInsets, false)
                case .pins:
                    CapturePinsView(manager: capture.pinManager)
                        .environment(\.pluginContentHasInsets, false)
                case .shortcuts:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            CaptureGlobalShortcutSettingsView(feature: feature)
                            CaptureLocalShortcutSettingsView()
                        }
                        .padding(.horizontal, PanelLayout.contentInset)
                        .padding(.bottom, 16)
                    }
                    .scrollContentBackground(.hidden)
                case .options:
                    ScreenshotSettingsView(mouse: capture.globalMouse, capture: capture, showLocalShortcuts: false)
                }
            }
        }
    }
}
