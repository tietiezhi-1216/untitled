import AppKit

enum CapturePixelColorFormat: String {
    case hex, rgb

    static let preferenceKey = "capture.selection.colorFormat"

    var next: Self { self == .hex ? .rgb : .hex }
}

struct CaptureSampledPixel: Equatable {
    let x: Int
    let y: Int
    let red: Int
    let green: Int
    let blue: Int

    func text(in format: CapturePixelColorFormat) -> String {
        switch format {
        case .hex: String(format: "#%02X%02X%02X", red, green, blue)
        case .rgb: "rgb(\(red), \(green), \(blue))"
        }
    }

    var color: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}

@MainActor final class CapturePixelPickerView: NSView {
    enum CopyFeedback {
        case color, coordinates, failed

        var title: String {
            switch self {
            case .color: "已复制色值"
            case .coordinates: "已复制坐标"
            case .failed: "复制失败，请重试"
            }
        }
    }

    private static let radius = 6
    private static let cell: CGFloat = 11
    private static let loupeSide = CGFloat(2 * radius + 1) * cell
    private static let width: CGFloat = 210
    private static let compactHeight: CGFloat = 46
    private static let expandedHeight = loupeSide + 72
    // CoreText shapes asynchronously. Keep fixed fonts alive for the process
    // lifetime instead of minting transient NSFont values inside every draw.
    private static let coordinateFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private static let valueFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
    private static let hintFont = NSFont.systemFont(ofSize: 10)
    private lazy var sampleContext: CGContext? = {
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return try? CaptureImage.context(width: 1, height: 1, colorSpace: sRGB)
    }()
    private var source: CGImage?
    private var pixel: CaptureSampledPixel?
    private var loupe: NSImage?
    private var loupeRegion: CGRect = .zero
    private var magnified = false
    private var hint = ""
    private(set) var value: String?
    var feedback: CopyFeedback? {
        didSet { if oldValue != feedback { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    func sample(_ image: CGImage, at point: CGPoint, in bounds: CGRect) -> CaptureSampledPixel? {
        guard bounds.contains(point), bounds.width > 0, bounds.height > 0 else { return nil }
        let x = min(image.width - 1, Int((point.x - bounds.minX) * CGFloat(image.width) / bounds.width))
        let y = min(image.height - 1, Int((point.y - bounds.minY) * CGFloat(image.height) / bounds.height))
        if source === image, let pixel, pixel.x == x, pixel.y == y { return pixel }

        discardSample()
        let rect = CGRect(x: x, y: y, width: 1, height: 1)
        guard let sampleContext, let crop = image.cropping(to: rect) else { return nil }
        sampleContext.setBlendMode(.copy)
        sampleContext.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let bytes = sampleContext.data?.assumingMemoryBound(to: UInt8.self), bytes[3] > 0 else { return nil }
        let alpha = Int(bytes[3])
        let sample = CaptureSampledPixel(x: x, y: y,
            red: (Int(bytes[0]) * 255 + alpha / 2) / alpha,
            green: (Int(bytes[1]) * 255 + alpha / 2) / alpha,
            blue: (Int(bytes[2]) * 255 + alpha / 2) / alpha)
        source = image
        pixel = sample
        return sample
    }

    func show(at point: CGPoint, in area: CGRect, format: CapturePixelColorFormat, magnify: Bool, copyKey: String?) {
        let available = area.insetBy(dx: 8, dy: 8)
        guard let pixel, available.width >= Self.width, available.height >= Self.compactHeight else {
            dismiss()
            return
        }
        let showsLoupe = magnify && available.height >= Self.expandedHeight
        let height = showsLoupe ? Self.expandedHeight : Self.compactHeight
        let offset: CGFloat = 18
        let x = point.x + offset + Self.width <= available.maxX ? point.x + offset : point.x - offset - Self.width
        let y = point.y + offset + height <= available.maxY ? point.y + offset : point.y - offset - height
        let origin = CGPoint(x: min(max(x, available.minX), available.maxX - Self.width),
                             y: min(max(y, available.minY), available.maxY - height))
        let nextFrame = CGRect(origin: origin, size: CGSize(width: Self.width, height: height))
        if frame != nextFrame { frame = nextFrame }

        let previousValue = value
        let previousHint = hint
        value = pixel.text(in: format)
        hint = [feedback?.title ?? copyKey.map { "\($0) 复制" }, "⇧ 换格式", showsLoupe ? "⌥C 坐标" : "⌥ 放大"]
            .compactMap { $0 }.joined(separator: " · ")
        let rebuildLoupe = showsLoupe && loupe == nil
        if rebuildLoupe { prepareLoupe(for: pixel) }
        if !showsLoupe { loupe = nil }
        if isHidden || previousValue != value || previousHint != hint || magnified != showsLoupe || rebuildLoupe {
            needsDisplay = true
        }
        magnified = showsLoupe
        isHidden = false
    }

    func dismiss() {
        isHidden = true
        discardSample()
        value = nil
    }

    private func discardSample() {
        source = nil
        pixel = nil
        feedback = nil
        loupe = nil
    }

    private func prepareLoupe(for pixel: CaptureSampledPixel) {
        guard let source else { return }
        let diameter = 2 * Self.radius + 1
        let region = CGRect(x: pixel.x - Self.radius, y: pixel.y - Self.radius, width: diameter, height: diameter)
        let clipped = region.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard let crop = source.cropping(to: clipped) else { return }
        loupe = NSImage(cgImage: crop, size: .zero)
        loupeRegion = CGRect(x: (clipped.minX - region.minX) * Self.cell, y: (clipped.minY - region.minY) * Self.cell,
                            width: clipped.width * Self.cell, height: clipped.height * Self.cell)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let value, let pixel else { return }
        let background = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.windowBackgroundColor.setFill()
        background.fill()
        NSColor.separatorColor.setStroke()
        background.stroke()

        let rowY = magnified ? Self.loupeSide + 32 : 7
        if magnified {
            drawLoupe()
            drawText("\(pixel.x), \(pixel.y)", at: CGPoint(x: 10, y: Self.loupeSide + 12),
                     font: Self.coordinateFont, color: .secondaryLabelColor)
        }
        let swatch = NSBezierPath(roundedRect: CGRect(x: 10, y: rowY + 1, width: 16, height: 16), xRadius: 4, yRadius: 4)
        pixel.color.setFill()
        swatch.fill()
        NSColor.separatorColor.setStroke()
        swatch.stroke()
        drawText(value, at: CGPoint(x: 34, y: rowY), font: Self.valueFont, color: .labelColor)
        drawText(hint, at: CGPoint(x: 10, y: rowY + 22), font: Self.hintFont,
                 color: feedback == .failed ? .systemRed : .secondaryLabelColor)
    }

    private func drawLoupe() {
        let grid = CGRect(x: (bounds.width - Self.loupeSide) / 2, y: 7, width: Self.loupeSide, height: Self.loupeSide)
        NSColor.black.withAlphaComponent(0.25).setFill()
        grid.fill()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .none
        loupe?.draw(in: loupeRegion.offsetBy(dx: grid.minX, dy: grid.minY), from: .zero,
                    operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()

        let lines = NSBezierPath()
        for index in 1...2 * Self.radius {
            let offset = CGFloat(index) * Self.cell
            lines.move(to: CGPoint(x: grid.minX + offset, y: grid.minY))
            lines.line(to: CGPoint(x: grid.minX + offset, y: grid.maxY))
            lines.move(to: CGPoint(x: grid.minX, y: grid.minY + offset))
            lines.line(to: CGPoint(x: grid.maxX, y: grid.minY + offset))
        }
        NSColor.black.withAlphaComponent(0.3).setStroke()
        lines.lineWidth = 0.5
        lines.stroke()

        let center = NSBezierPath(rect: CGRect(x: grid.midX - Self.cell / 2, y: grid.midY - Self.cell / 2,
                                              width: Self.cell, height: Self.cell))
        NSColor.black.setStroke()
        center.lineWidth = 3
        center.stroke()
        NSColor.white.setStroke()
        center.lineWidth = 1
        center.stroke()
    }

    private func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor) {
        (text as NSString).draw(at: point, withAttributes: [.font: font, .foregroundColor: color])
    }
}
