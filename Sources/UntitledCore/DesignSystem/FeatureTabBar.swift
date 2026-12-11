import SwiftUI

/// Shared top segmented tab bar for all feature workspaces so tabs always sit at the
/// exact same left-aligned position and height across every module.
package struct FeatureTabBar<Page: Hashable & CaseIterable & RawRepresentable, Trailing: View>: View
where Page.RawValue == String, Page.AllCases: RandomAccessCollection {
    @Binding private var selection: Page
    private let label: String
    private let trailing: Trailing

    package init(
        _ label: String,
        selection: Binding<Page>,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.label = label
        self._selection = selection
        self.trailing = trailing()
    }

    package var body: some View {
        HStack(spacing: 12) {
            Picker(label, selection: $selection) {
                ForEach(Array(Page.allCases), id: \.self) { page in
                    Text(page.rawValue).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 8)

            trailing
        }
        .frame(minHeight: 30)
        .padding(.horizontal, PanelLayout.contentInset)
    }
}

package extension FeatureTabBar where Trailing == EmptyView {
    init(_ label: String, selection: Binding<Page>) {
        self.init(label, selection: selection) { EmptyView() }
    }
}
