import SwiftUI
import UntitledCore

package struct PeripheralSharingFeatureView: View {
    let feature: PeripheralSharingFeature
    @EnvironmentObject private var store: AppStore

    package init(feature: PeripheralSharingFeature) { self.feature = feature }

    package var body: some View {
        let controller = feature.controller(in: store)
        SharingPluginView(controller: controller)
    }
}
