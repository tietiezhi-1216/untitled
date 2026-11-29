import SwiftUI

struct XiaomiRemoteMappingGrid: View {
    @ObservedObject var controls: XiaomiRemoteControls
    @Binding var selection: XiaomiRemoteButton
    @Binding var gesture: XiaomiButtonGesture
    let isTalking: Bool

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 10)], spacing: 10) {
            ForEach(XiaomiRemoteButton.allCases) { button in
                keyCard(button)
            }
        }
    }

    private func keyCard(_ button: XiaomiRemoteButton) -> some View {
        let selected = button == selection
        let active = controls.pressed.contains(button) || (button == .voice && isTalking)
        let bindings = controls.preferences.mappings(for: button, profile: controls.preferences.selectedProfile)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                selection = button
            } label: {
                Label(button.title, systemImage: button.symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(active ? Color.teal : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(active ? "已按下" : "")

            if button == .voice {
                Text(controls.preferences.voiceShortcut.title)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else {
                HStack(spacing: 8) {
                    ForEach(XiaomiButtonGesture.allCases) { trigger in
                        let binding = bindings[trigger]
                        Button {
                            selection = button
                            gesture = trigger
                        } label: {
                            Text(binding.isConfigured ? binding.summary : trigger.title)
                                .font(.caption).lineLimit(1)
                                .foregroundStyle(binding.isConfigured ? .primary : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help("\(button.title) · \(trigger.title) · \(binding.summary)")
                        .accessibilityLabel("\(button.title)键\(trigger.title)")
                    }
                }
            }
        }
        .padding(10)
        .background(active ? Color.teal.opacity(0.12) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(selected ? Color.accentColor : .clear)
                .allowsHitTesting(false)
        }
    }
}
