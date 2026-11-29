import SwiftUI

/// Front of the silver RC003. The shell, navigation ring, volume rocker and their hit targets
/// share one coordinate system so pointer and VoiceOver selection identify the same key.
struct XiaomiRemoteDiagram: View {
    @Binding var selection: XiaomiRemoteButton
    let pressed: Set<XiaomiRemoteButton>
    let isTalking: Bool

    private let shell = RoundedRectangle(cornerRadius: 7, style: .continuous)
    private let graphite = LinearGradient(colors: [Color(white: 0.23), Color(white: 0.12)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
    private let columns: [Gradient.Stop] = [
        .init(color: .init(white: 0.33), location: 0),
        .init(color: .init(white: 0.72), location: 0.035),
        .init(color: .init(white: 0.55), location: 0.065),
        .init(color: .init(white: 0.80), location: 0.105),
        .init(color: .init(white: 0.88), location: 0.48),
        .init(color: .init(white: 0.79), location: 0.92),
        .init(color: .init(white: 0.96), location: 0.96),
        .init(color: .init(white: 0.50), location: 1),
    ]

    var body: some View {
        ZStack(alignment: .topLeading) {
            shell.fill(LinearGradient(stops: columns, startPoint: .leading, endPoint: .trailing))
                .overlay { shell.strokeBorder(.white.opacity(0.4)) }
                .shadow(color: .black.opacity(0.25), radius: 4, y: 3)
            Circle().fill(graphite).overlay { Circle().strokeBorder(.black, lineWidth: 1.3) }
                .frame(width: 101, height: 101).position(x: 61, y: 104)
            Capsule().fill(graphite).overlay { Capsule().strokeBorder(.black, lineWidth: 1.2) }
                .frame(width: 40, height: 88).position(x: 86, y: 204)
            ForEach(XiaomiRemoteButton.allCases) { button in
                let key = placement(button)
                Button { selection = button } label: {
                    ZStack {
                        if key.hasCap {
                            Circle().fill(key.light ? AnyShapeStyle(Color(white: 0.83)) : AnyShapeStyle(graphite))
                                .overlay { Circle().strokeBorder(.black.opacity(0.85)) }
                        }
                        if let glyph = key.glyph {
                            if button == .tv {
                                Text("TV").font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 2).overlay { RoundedRectangle(cornerRadius: 3).stroke() }
                            } else {
                                Image(systemName: glyph).font(.system(size: key.light ? 12 : 14, weight: .medium))
                            }
                        }
                        if pressed.contains(button) || (button == .voice && isTalking) {
                            Circle().fill(Color.teal.opacity(0.5))
                        }
                        if selection == button {
                            Circle().strokeBorder(Color.accentColor, lineWidth: 2.5)
                        }
                    }
                    .foregroundStyle(key.light ? Color.black : Color.white)
                    .frame(width: key.diameter, height: key.diameter)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(button.title + "键")
                .accessibilityAddTraits(selection == button ? .isSelected : [])
                .help(button.title + "键")
                .position(x: key.x, y: key.y)
            }
        }
        .frame(width: 122, height: 496)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("小米蓝牙遥控器 2 Pro（RC003）")
    }

    private struct Key {
        let x: CGFloat, y: CGFloat, diameter: CGFloat
        var glyph: String?
        var hasCap = true
        var light = false

        init(_ x: CGFloat, _ y: CGFloat, _ diameter: CGFloat, _ glyph: String? = nil,
             cap: Bool = true, light: Bool = false) {
            self.x = x
            self.y = y
            self.diameter = diameter
            self.glyph = glyph
            self.hasCap = cap
            self.light = light
        }
    }

    private func placement(_ button: XiaomiRemoteButton) -> Key {
        switch button {
        case .power: .init(30, 30, 28, "power", light: true)
        case .voice: .init(92, 30, 28, "mic", light: true)
        case .confirm: .init(61, 104, 51)
        case .up: .init(61, 66, 25, cap: false)
        case .down: .init(61, 142, 25, cap: false)
        case .left: .init(23, 104, 25, cap: false)
        case .right: .init(99, 104, 25, cap: false)
        case .back: .init(36, 180, 40, "chevron.left")
        case .home: .init(36, 226, 40, "house")
        case .menu: .init(36, 272, 40, "line.3.horizontal")
        case .volumeUp: .init(86, 180, 39, "plus", cap: false)
        case .volumeDown: .init(86, 226, 39, "minus", cap: false)
        case .tv: .init(86, 272, 40, "tv")
        }
    }
}
