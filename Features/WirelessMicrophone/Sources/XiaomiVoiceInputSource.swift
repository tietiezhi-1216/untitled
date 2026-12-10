import Carbon
import Foundation

@MainActor final class XiaomiVoiceInputSource {
    struct Choice: Identifiable {
        let id: String
        let name: String
    }
    private var previous: TISInputSource?
    private var selected: String?

    static func string(_ source: TISInputSource, _ property: CFString) -> String? {
        guard let value = TISGetInputSourceProperty(source, property) else { return nil }
        return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
    }

    private static func sources() -> [TISInputSource] {
        let filter: [String: Any] = [kTISPropertyInputSourceIsSelectCapable as String:true,
                                     kTISPropertyInputSourceIsEnabled as String:true,
                                     kTISPropertyInputSourceCategory as String:kTISCategoryKeyboardInputSource as String]
        return TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    static func choices() -> [Choice] {
        sources().compactMap { source in
            guard let id = string(source, kTISPropertyInputSourceID), let name = string(source, kTISPropertyLocalizedName) else { return nil }
            return Choice(id: id, name: name)
        }
    }

    func use(_ id: String?) {
        restore()
        guard let id, let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              Self.string(current, kTISPropertyInputSourceID) != id,
              let source = Self.sources().first(where: { Self.string($0, kTISPropertyInputSourceID) == id }),
              TISSelectInputSource(source) == noErr else { return }
        previous = current
        selected = id
    }

    func restore() {
        defer { previous = nil; selected = nil }
        guard let previous, let selected, let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              Self.string(current, kTISPropertyInputSourceID) == selected else { return }
        TISSelectInputSource(previous)
    }
}
