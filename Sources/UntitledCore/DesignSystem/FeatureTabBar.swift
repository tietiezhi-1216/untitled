import SwiftUI

/// Unified borderless single-row workspace header (Option D + F):
/// - Left: bold feature title + subtle `?` info button (popover + tooltip for feature description).
/// - Right: segmented tabs and/or contextual action buttons in the top-right corner.
/// - No feature toggle switch (toggles live in Settings → 功能模块) and no horizontal divider seam.
package struct FeaturePageHeader<Trailing: View>: View {
    private let title: String
    private let summary: String
    private let trailing: Trailing

    package init(
        title: String,
        summary: String,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.summary = summary
        self.trailing = trailing()
    }

    package var body: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .center, spacing: 7) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                if !summary.isEmpty {
                    FeatureInfoButton(title: title, summary: summary)
                }
            }

            Spacer(minLength: 12)

            trailing
        }
        .frame(minHeight: PanelLayout.pageHeaderHeight)
        .padding(.horizontal, PanelLayout.contentInset)
        .padding(.top, 10)
    }
}

package extension FeaturePageHeader where Trailing == EmptyView {
    init(title: String, summary: String) {
        self.init(title: title, summary: summary) { EmptyView() }
    }
}

package extension FeaturePageHeader {
    /// Unified single-row header with segmented tabs (and optional trailing action buttons)
    /// placed cleanly in the top-right corner.
    init<Page: Hashable & CaseIterable & RawRepresentable, Actions: View>(
        title: String,
        summary: String,
        selection: Binding<Page>,
        hasActions: Bool = true,
        @ViewBuilder actions: () -> Actions
    ) where Page.RawValue == String, Page.AllCases: RandomAccessCollection, Trailing == FeatureHeaderControls<Page, Actions> {
        self.init(title: title, summary: summary) {
            FeatureHeaderControls(
                label: title,
                selection: selection,
                hasActions: hasActions,
                actions: actions
            )
        }
    }

    /// Unified single-row header with segmented tabs in the top-right corner and no extra action buttons.
    init<Page: Hashable & CaseIterable & RawRepresentable>(
        title: String,
        summary: String,
        selection: Binding<Page>
    ) where Page.RawValue == String, Page.AllCases: RandomAccessCollection, Trailing == FeatureHeaderControls<Page, EmptyView> {
        self.init(title: title, summary: summary, selection: selection, hasActions: false) {
            EmptyView()
        }
    }
}

package struct FeatureHeaderControls<Page: Hashable & CaseIterable & RawRepresentable, Actions: View>: View
where Page.RawValue == String, Page.AllCases: RandomAccessCollection {
    @Binding private var selection: Page
    private let label: String
    private let hasActions: Bool
    private let actions: Actions

    package init(
        label: String,
        selection: Binding<Page>,
        hasActions: Bool,
        @ViewBuilder actions: () -> Actions
    ) {
        self.label = label
        self._selection = selection
        self.hasActions = hasActions
        self.actions = actions()
    }

    package var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Picker(label, selection: $selection) {
                ForEach(Array(Page.allCases), id: \.self) { page in
                    Text(page.rawValue).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            if hasActions {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 18)
                HStack(alignment: .center, spacing: 8) {
                    actions
                }
            }
        }
    }
}

private struct FeatureInfoButton: View {
    let title: String
    let summary: String
    @ViewState private var showingPopover = false
    @ViewState private var hovered = false

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            Image(systemName: "questionmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.primary.opacity(hovered || showingPopover ? 0.92 : 0.56))
                .frame(width: 20, height: 20)
                .background(
                    Color.primary.opacity(hovered || showingPopover ? 0.14 : 0.08),
                    in: Circle()
                )
                .overlay {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
        .buttonStyle(.plain)
        .help(summary)
        .accessibilityLabel("\(title)说明")
        .onHover { hovered = $0 }
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: 280, alignment: .leading)
        }
    }
}
