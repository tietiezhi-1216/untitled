import Foundation

struct RemoteKeyRules: Codable {
    typealias Row = [String: UInt64]
    static let src = "HIDKeyboardModifierMappingSrc"
    static let dst = "HIDKeyboardModifierMappingDst"
    let boot: String
    let usages: [UInt64]
    let originals: [Row]

    init(boot: String, usages: [UInt64], current: [Row]) {
        self.boot = boot
        self.usages = usages
        originals = current.filter { usages.contains($0[Self.src] ?? 0) }
    }

    func masked(_ current: [Row]) -> [Row] {
        current.filter { !usages.contains($0[Self.src] ?? 0) } + usages.map(mask)
    }

    func restored(_ current: [Row]) -> [Row] {
        // An unrelated rule, or a new rule for the same physical key, belongs to its writer.
        let owned = Set(usages.filter { usage in current.filter { $0[Self.src] == usage } == [mask(usage)] })
        return current.filter { !owned.contains($0[Self.src] ?? 0) } + originals.filter { owned.contains($0[Self.src] ?? 0) }
    }

    private func mask(_ usage: UInt64) -> Row { [Self.src: usage, Self.dst: 0] }
}
