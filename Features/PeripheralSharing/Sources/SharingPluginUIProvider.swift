import SwiftUI
import UntitledCore

package struct PeripheralSharingFeatureView: View {
    let feature: PeripheralSharingFeature
    @EnvironmentObject private var store: AppStore
    @ViewState private var page = Page.workspace

    enum Page: String, CaseIterable {
        case workspace = "连接与布局"
        case shortcuts = "快捷键"
    }

    package init(feature: PeripheralSharingFeature) { self.feature = feature }

    package var body: some View {
        let controller = feature.controller(in: store)
        FeaturePageScaffold {
            FeaturePageHeader(
                title: FeatureID.peripheralSharing.title,
                summary: FeatureID.peripheralSharing.subtitle,
                selection: $page
            )
        } content: {
            FeatureTabContent(page: page) { activePage in
                switch activePage {
                case .workspace:
                    ScrollView {
                        SharingPluginView(controller: controller)
                            .padding(.horizontal, PanelLayout.contentInset)
                            .padding(.bottom, 16)
                    }
                    .scrollContentBackground(.hidden)
                case .shortcuts:
                    ScrollView {
                        FeatureShortcutsCard(
                            feature: .peripheralSharing,
                            title: "外设共享快捷键",
                            defaultCommands: feature.defaultCommands,
                            footer: "支持在多台已配对 Mac 间快速启停共享、切换键鼠控制目标或紧急停止全部共享。"
                        )
                        .padding(.horizontal, PanelLayout.contentInset)
                        .padding(.bottom, 16)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
        }
    }
}
