import AppKit
import Foundation

/// One nonactivating, click-through feedback panel, shown only for a configured physical action.
@MainActor final class WirelessMicrophoneFeedback {
    private var panel: NSPanel?
    private var timer: Task<Void, Never>?

    func show(_ text: String) {
        hide()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        field.lineBreakMode = .byTruncatingTail
        field.sizeToFit()
        let width = min(360, max(100, field.frame.width + 30))
        let frame = CGRect(x: screen.visibleFrame.midX - width / 2, y: screen.visibleFrame.minY + 64, width: width, height: 40)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless,.nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        let background = NSVisualEffectView(frame: .init(origin: .zero, size: frame.size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        field.frame = CGRect(x: 15, y: 11, width: width - 30, height: 18)
        background.addSubview(field)
        panel.contentView = background
        panel.orderFrontRegardless()
        self.panel = panel
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            self?.hide()
        }
    }

    func hide() { timer?.cancel(); timer = nil; panel?.orderOut(nil); panel = nil }
}
