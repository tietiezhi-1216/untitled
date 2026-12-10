import Foundation

struct DictationHUDStyle: Equatable, Sendable {
    static let defaults = Self()
    static let captionHeight: CGFloat = 23

    var compactWidth: CGFloat = 88
    var compactHeight: CGFloat = 38
    var maximumWidth: CGFloat = 296
    var expandedHeight: CGFloat = 48
    var minimumCaptionWidth: CGFloat = 128
    var contentInset: CGFloat = 15
    var openingDuration: TimeInterval = 0.34
    var growthDuration: TimeInterval = 0.21
    var waveFadeEnd: CGFloat = 0.73
    var captionFadeStart: CGFloat = 0.26
    var driftSpeed: Double = 1
    var driftAmount: CGFloat = 1
    var poolOpacity: CGFloat = 1
    var poolColors: [SIMD3<Double>] = [
        .init(0.19, 0.86, 0.76), .init(0.22, 0.52, 1), .init(0.62, 0.39, 1),
        .init(0.98, 0.43, 0.72), .init(1, 0.70, 0.37),
    ]

    var compact: CGSize { .init(width: compactWidth, height: compactHeight) }
    var expanded: CGSize { .init(width: maximumWidth, height: expandedHeight) }
    func captionWidth(in width: CGFloat) -> CGFloat { max(1, width - 2 * contentInset) }
}
