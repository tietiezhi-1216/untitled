import SwiftUI

struct XiaomiRemoteMappingCanvas: View {
    @ObservedObject var controls: XiaomiRemoteControls
    @Binding var selection: XiaomiRemoteButton
    @Binding var gesture: XiaomiButtonGesture
    let isTalking: Bool
    private static let left: [XiaomiRemoteButton] = [.power,.up,.left,.back,.home,.menu]
    private static let right: [XiaomiRemoteButton] = [.voice,.right,.confirm,.down,.volumeUp,.volumeDown,.tv]

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            if width >= 440 {
                let card = min(240, (width - 166) / 2)
                ZStack {
                    Canvas { context, size in
                        for (side, buttons) in [(false, Self.left), (true, Self.right)] {
                            for (i, button) in buttons.enumerated() {
                                let x = side ? size.width - card : card
                                let y = row(i, count: buttons.count)
                                let anchor = point(button, width: size.width)
                                var path = Path()
                                path.move(to: .init(x: x, y: y))
                                path.addCurve(to: anchor, control1: .init(x: x + (side ? -20 : 20), y: y),
                                              control2: .init(x: anchor.x + (side ? 16 : -16), y: anchor.y))
                                let active = button == selection || controls.pressed.contains(button)
                                context.stroke(path, with: .color(active ? .accentColor : .secondary.opacity(0.32)), lineWidth: active ? 1.5 : 0.8)
                            }
                        }
                    }.allowsHitTesting(false)
                    XiaomiRemoteDiagram(selection: $selection, pressed: controls.pressed, isTalking: isTalking)
                        .position(x: width / 2, y: 253)
                    column(Self.left, width: card, x: card / 2)
                    column(Self.right, width: card, x: width - card / 2)
                }
            } else {
                HStack(alignment: .top) {
                    XiaomiRemoteDiagram(selection: $selection, pressed: controls.pressed, isTalking: isTalking)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(XiaomiRemoteButton.allCases) { button in
                            Button(button.title) { selection = button }.buttonStyle(.link)
                        }
                    }
                }.frame(maxWidth: .infinity)
            }
        }
        .frame(height: 506)
    }

    private func row(_ index: Int, count: Int) -> CGFloat {
        32 + CGFloat(index) * 436 / CGFloat(count - 1)
    }

    private func column(_ buttons: [XiaomiRemoteButton], width: CGFloat, x: CGFloat) -> some View {
        ForEach(Array(buttons.enumerated()), id: \.element) { i, button in
            let bindings = controls.preferences.mappings(for: button, profile: controls.preferences.selectedProfile)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    selection = button
                } label: {
                    Label(button.title, systemImage: button.symbol).font(.callout.bold())
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if button == .voice {
                    Text(controls.preferences.voiceShortcut.title).font(.caption).lineLimit(1)
                } else {
                    HStack(spacing: 6) {
                        ForEach(XiaomiButtonGesture.allCases) { trigger in
                            Button {
                                selection = button
                                gesture = trigger
                            } label: {
                                Text(bindings[trigger].isConfigured ? bindings[trigger].summary : trigger.title)
                                    .font(.caption2).lineLimit(1)
                                    .foregroundStyle(bindings[trigger].isConfigured ? .primary : .secondary)
                            }.buttonStyle(.plain).help("\(button.title) · \(trigger.title) · \(bindings[trigger].summary)")
                            .accessibilityLabel("\(button.title)键\(trigger.title)")
                        }
                    }
                }
            }
            .padding(7)
            .frame(width: width, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(button == selection ? Color.accentColor : .secondary.opacity(0.2)) }
            .position(x: x, y: row(i, count: buttons.count))
        }
    }

    private func point(_ button: XiaomiRemoteButton, width: CGFloat) -> CGPoint {
        let coordinates: (CGFloat, CGFloat) = switch button {
        case .power: (-31,30)
        case .voice: (31,30)
        case .up: (0,66)
        case .down: (0,142)
        case .left: (-38,104)
        case .right: (38,104)
        case .confirm: (0,104)
        case .back: (-25,180)
        case .home: (-25,226)
        case .menu: (-25,272)
        case .volumeUp: (25,180)
        case .volumeDown: (25,226)
        case .tv: (25,272)
        }
        return .init(x: width / 2 + coordinates.0, y: 5 + coordinates.1)
    }
}
