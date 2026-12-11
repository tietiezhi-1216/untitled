import SwiftUI
import UntitledCore

package struct CaptureFeatureView: View {
    let feature: CaptureFeature
    @EnvironmentObject private var store: AppStore
    @ViewState private var page = Page.history

    enum Page: String, CaseIterable {
        case history = "历史记录"
        case pins = "贴图"
        case shortcuts = "快捷键"
        case options = "偏好设置"
    }

    package init(feature: CaptureFeature) { self.feature = feature }

    package var body: some View {
        let capture = feature.screenshots(in: store)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker("截图与录屏", selection: $page) {
                    ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)

                Spacer(minLength: 8)

                Button {
                    Task {
                        do { try await feature.perform(.captureRegion, in: store) }
                        catch { store.handleExecutionError(error) }
                    }
                } label: {
                    Label("区域截图", systemImage: "viewfinder")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!store.isEnabled(.screenshot) || capture.busy)

                Button {
                    Task {
                        do { try await feature.perform(.captureRecording, in: store) }
                        catch { store.handleExecutionError(error) }
                    }
                } label: {
                    Label(capture.isRecording ? "停止录屏" : "录屏", systemImage: capture.isRecording ? "stop.circle.fill" : "record.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!store.isEnabled(.screenshot) || (capture.busy && !capture.isRecording))
            }
            .padding(.horizontal, PanelLayout.contentInset)

            Group {
                switch page {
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
            .id(page)
            .transition(.opacity)
            .panelUnifiedOverlayScrollbar()
        }
        .animation(.easeInOut(duration: 0.18), value: page)
    }
}
