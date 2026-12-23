import Foundation

package struct HostUpdateLogEntry: Decodable, Identifiable, Equatable, Sendable {
    package let version: String
    package let build: String
    package let date: String
    package let title: String
    package let changes: [String]

    package var id: String { version }
}

/// Bundled release history for the software update panel. Reads only the local
/// `UpdateLog.json` resource; no network request or user data is involved.
package enum HostUpdateLog {
    package static let resourceName = "UpdateLog"
    package static let resourceExtension = "json"
    package static let maximumEntries = 100
    package static let maximumBytes = 256 * 1024
    package static let bundled: [HostUpdateLogEntry] = load()

    package static func load(bundle: Bundle = .main) -> [HostUpdateLogEntry] {
        guard let url = bundle.url(forResource: resourceName, withExtension: resourceExtension),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize, fileSize > 0, fileSize <= maximumBytes,
              let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    package static func decode(_ data: Data) -> [HostUpdateLogEntry] {
        guard data.count > 0, data.count <= maximumBytes,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.schemaVersion == 1,
              payload.entries.count <= 1_000 else { return [] }
        var seenVersions = Set<String>()
        var seenBuilds = Set<String>()
        var parsed: [(version: Version, entry: HostUpdateLogEntry)] = []
        for entry in payload.entries {
            guard isValid(entry),
                  seenVersions.insert(entry.version).inserted,
                  seenBuilds.insert(entry.build).inserted,
                  let version = Version(entry.version) else { return [] }
            parsed.append((version, entry))
        }
        parsed.sort { $0.version > $1.version }
        return parsed.prefix(maximumEntries).map(\.entry)
    }

    private struct Payload: Decodable {
        let schemaVersion: Int
        let entries: [HostUpdateLogEntry]
    }

    private static func isValid(_ entry: HostUpdateLogEntry) -> Bool {
        guard entry.version.range(
            of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$"#,
            options: .regularExpression
        ) != nil,
            entry.build.range(of: #"^[1-9][0-9]*$"#, options: .regularExpression) != nil,
            entry.date.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
            !entry.title.isEmpty, entry.title.count <= 120,
            (1...32).contains(entry.changes.count) else { return false }
        return entry.changes.allSatisfy { !$0.isEmpty && $0.count <= 1_000 }
    }
}
