import AppKit
import ApplicationServices
import Carbon
import UntitledPluginSDK

@MainActor enum XiaomiApplicationAccess {
    static var front: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

    static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    static func element(_ object: CFTypeRef?) -> AXUIElement? {
        guard let object, CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
        return (object as! AXUIElement)
    }

    static func application(_ process: NSRunningApplication) -> AXUIElement {
        let app = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return app
    }

    static func editable(_ item: AXUIElement) -> Bool {
        let role = attribute(item, kAXRoleAttribute) as? String
        let subrole = attribute(item, kAXSubroleAttribute) as? String
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
            && subrole != kAXSecureTextFieldSubrole && !IsSecureEventInputEnabled()
    }

    static func focused(_ process: NSRunningApplication) -> AXUIElement? {
        element(attribute(application(process), kAXFocusedUIElementAttribute))
    }

    static func focus(rule: XiaomiApplicationRule?) throws {
        guard !IsSecureEventInputEnabled(), let process = front, process != .current,
              let window = element(attribute(application(process), kAXFocusedWindowAttribute)) else {
            throw PluginError.invalid("请先打开目标应用的窗口。")
        }
        if let current = focused(process), matches(current, rule) { return }
        var queue = [window], index = 0
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        while index < queue.count, index < 320, ContinuousClock.now < deadline {
            let item = queue[index]
            index += 1
            if matches(item, rule),
               AXUIElementSetAttributeValue(item, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { return }
            var children: CFArray?
            let room = min(45, 320 - queue.count)
            if room > 0, AXUIElementCopyAttributeValues(item, kAXChildrenAttribute as CFString, 0, room, &children) == .success,
               let nodes = children as? [AXUIElement] { queue += nodes }
        }
        throw PluginError.invalid("当前窗口没有找到匹配的可编辑输入框。可以在「聚焦与翻页」重新记录。")
    }

    private static func matches(_ item: AXUIElement, _ rule: XiaomiApplicationRule?) -> Bool {
        guard editable(item) else { return false }
        if let role = rule?.focusRole, (attribute(item, kAXRoleAttribute) as? String) != role { return false }
        if let id = rule?.focusIdentifier, (attribute(item, kAXIdentifierAttribute) as? String) != id { return false }
        return true
    }

    static func learnedRule(focus: Bool, existing: XiaomiApplicationRule?) throws -> (String, XiaomiApplicationRule) {
        guard let process = front, process != .current, let id = process.bundleIdentifier else {
            throw PluginError.invalid("请在倒计时内切换到目标应用。")
        }
        var rule = existing ?? .init()
        if focus {
            guard let node = focused(process), editable(node) else { throw PluginError.invalid("请先点击普通文本输入框。") }
            rule.focusRole = attribute(node, kAXRoleAttribute) as? String
            let value = attribute(node, kAXIdentifierAttribute) as? String
            rule.focusIdentifier = value?.isEmpty == false ? value : nil
        } else {
            guard let frame = windowFrame(process), let cursor = CGEvent(source: nil)?.location,
                  frame.contains(cursor) else { throw PluginError.invalid("请把鼠标放在目标窗口中需要翻页的位置。") }
            rule.scrollX = (cursor.x - frame.minX) / frame.width
            rule.scrollY = (cursor.y - frame.minY) / frame.height
        }
        return (id, rule)
    }

    private static func windowFrame(_ process: NSRunningApplication) -> CGRect? {
        guard let window = element(attribute(application(process), kAXFocusedWindowAttribute)),
              let p = attribute(window, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attribute(window, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size),
              size.width > 1, size.height > 1 else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func scroll(_ action: XiaomiScrollAction, rule: XiaomiApplicationRule?) {
        let frame = front.flatMap(windowFrame)
        let height = frame?.height ?? 740
        let delta: Double
        switch action {
        case .up: delta = 88
        case .down: delta = -88
        case .pageUp: delta = height * 0.88
        case .pageDown: delta = -height * 0.88
        case .halfUp: delta = height * 0.45
        case .halfDown: delta = -height * 0.45
        case .top: delta = 100_000
        case .bottom: delta = -100_000
        }
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0)
        if let frame, let x = rule?.scrollX, let y = rule?.scrollY {
            event?.location = .init(x: frame.minX + x * frame.width, y: frame.minY + y * frame.height)
        }
        event?.post(tap: .cghidEventTap)
    }

    static func pointer(_ action: XiaomiPointerAction, distance: Int) {
        guard var point = CGEvent(source: nil)?.location else { return }
        let dx = CGFloat(distance)
        switch action {
        case .up: point.y -= dx
        case .down: point.y += dx
        case .left: point.x -= dx
        case .right: point.x += dx
        case .click, .secondary, .double:
            let right = action == .secondary
            for count in 1...(action == .double ? 2 : 1) {
                for phase in (right ? [CGEventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]) {
                    let event = CGEvent(mouseEventSource: nil, mouseType: phase, mouseCursorPosition: point,
                                        mouseButton: right ? .right : .left)
                    event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
                    event?.post(tap: .cghidEventTap)
                }
            }
            return
        }
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    static func typePhrase(_ phrase: String) throws {
        guard !IsSecureEventInputEnabled(), let app = front, app != .current,
              let node = focused(app), editable(node) else { throw PluginError.invalid("请先聚焦目标应用的普通输入框。") }
        if AXUIElementSetAttributeValue(node, kAXSelectedTextAttribute as CFString, phrase as CFString) == .success { return }
        for character in phrase {
            let units = Array(String(character).utf16)
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            down.postToPid(app.processIdentifier)
            up.postToPid(app.processIdentifier)
        }
    }
}
