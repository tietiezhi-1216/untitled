import Foundation

/// Conversion from the private journal format to the local read-only MCP interface.
struct TranscriptQueries {
    typealias Object = [String: Any]
    enum Invalid: Error { case arguments }
    let rows: [Object]
    private let iso = ISO8601DateFormatter()
    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    struct Record {
        let id: String, app: String, bundle: String, zone: String, source: String, text: String
        let start: Date, end: Date
        init?(_ item: Object) {
            guard let id = item["id"] as? String, UUID(uuidString: id) != nil,
                  let name = item["application"] as? String, let body = item["text"] as? String,
                  let when = item["date"] as? Double else { return nil }
            self.id = id
            app = name
            text = body
            end = Date(timeIntervalSinceReferenceDate: when)
            start = Date(timeIntervalSinceReferenceDate: item["startedAt"] as? Double ?? when)
            bundle = item["bundleIdentifier"] as? String ?? ""
            zone = item["timeZoneIdentifier"] as? String ?? TimeZone.current.identifier
            source = item["source"] as? String ?? "unknown"
        }
    }

    static let tools: [Object] = {
        let string = ["type":"string"]
        let filters: Object = [
            "startedAtOrAfter":["type":"string","format":"date-time"], "endedAtBefore":["type":"string","format":"date-time"],
            "bundleIdentifiers":["type":"array","maxItems":100,"items":string], "order":["type":"string","enum":["ascending","descending"]],
            "limit":["type":"integer","minimum":1,"maximum":500], "cursor":string
        ]
        let search: Object = ["query":string, "application":string, "limit":["type":"integer","minimum":1,"maximum":50],
                              "offset":["type":"integer","minimum":0,"maximum":500]]
        func tool(_ name: String, _ description: String, _ properties: Object) -> Object {
            ["name":name,"description":description,"inputSchema":["type":"object","properties":properties,"additionalProperties":false],
             "annotations":["readOnlyHint":true,"openWorldHint":false]]
        }
        return [tool("list_transcript_apps","List applications with locally saved dictation.",[:]),
                tool("query_transcripts","Read saved dictation by application and time, with cursor pagination.",filters),
                tool("search_history","Find saved text by phrase or application name.",search)]
    }()

    func call(_ name: String, _ args: Object) throws -> Object {
        let records = rows.compactMap(Record.init)
        var data: Any
        var result: Object = [:]
        switch name {
        case "list_transcript_apps":
            guard args.isEmpty else { throw Invalid.arguments }
            let groups = Dictionary(grouping: records) { $0.bundle.isEmpty ? $0.app : $0.bundle }
            let apps: [Object] = groups.values.compactMap { group in
                guard let first = group.min(by: { $0.end < $1.end }), let last = group.max(by: { $0.end < $1.end }) else { return nil }
                return ["bundleIdentifier":last.bundle,"applicationName":last.app,"recordCount":group.count,
                        "earliestEndedAt":iso.string(from:first.end),"latestEndedAt":iso.string(from:last.end)]
            }
            let value: Object = ["applications":apps.sorted { ($0["applicationName"] as? String ?? "") < ($1["applicationName"] as? String ?? "") },
                                 "skippedFileCount":0]
            data = value
            result["structuredContent"] = value
        case "query_transcripts":
            let value = try page(records, args)
            data = value
            result["structuredContent"] = value
        case "search_history":
            guard Set(args.keys).isSubset(of: ["query","application","offset","limit"]) else { throw Invalid.arguments }
            let query = try string("query", args, max: 512) ?? "", application = try string("application", args, max: 256) ?? ""
            let offset = try number("offset", args, fallback: 0, range: 0...500), limit = try number("limit", args, fallback: 20, range: 1...50)
            data = Array(records.filter {
                (query.isEmpty || $0.text.localizedCaseInsensitiveContains(query)) && (application.isEmpty || $0.app.localizedCaseInsensitiveContains(application))
            }.sorted { $0.end > $1.end }.dropFirst(offset).prefix(limit)).map {
                ["date":iso.string(from: $0.end),"application":$0.app,"text":$0.text]
            }
        default: throw Invalid.arguments
        }
        let payload = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
        result["content"] = [["type":"text","text":String(decoding: payload, as: UTF8.self)]]
        return result
    }

    private struct Cursor: Codable { let end: Date; let id: String }

    private func page(_ records: [Record], _ args: Object) throws -> Object {
        guard Set(args.keys).isSubset(of: ["order","startedAtOrAfter","endedAtBefore","limit","bundleIdentifiers","cursor"]) else { throw Invalid.arguments }
        let order = try string("order", args) ?? "descending"
        guard ["ascending","descending"].contains(order) else { throw Invalid.arguments }
        let ascending = order == "ascending"
        let limit = try number("limit", args, fallback: 50, range: 1...500)
        let since = try date("startedAtOrAfter", args), before = try date("endedAtBefore", args)
        if let since, let before, since > before { throw Invalid.arguments }
        var bundles: Set<String>?
        if let raw = args["bundleIdentifiers"] {
            guard let ids = raw as? [String], ids.count <= 100, ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 500 }) else { throw Invalid.arguments }
            if !ids.isEmpty { bundles = Set(ids) }
        }
        var cursor: Cursor?
        if let token = try string("cursor", args, max: 2048) {
            guard let bytes = Data(base64Encoded: token), let decoded = try? JSONDecoder().decode(Cursor.self, from: bytes),
                  UUID(uuidString: decoded.id) != nil else { throw Invalid.arguments }
            cursor = decoded
        }
        let filtered = records.filter { item in
            if let since, item.start < since { return false }
            if let before, item.end >= before { return false }
            if let bundles, !bundles.contains(item.bundle) { return false }
            if let cursor {
                let a = (item.end, item.id), b = (cursor.end, cursor.id)
                return ascending ? a > b : a < b
            }
            return true
        }.sorted { a, b in
            let first = (a.end, a.id), second = (b.end, b.id)
            return ascending ? first < second : first > second
        }
        let batch = filtered.prefix(limit), more = batch.count < filtered.count
        var next: Any = NSNull()
        if more, let tail = batch.last {
            next = try JSONEncoder().encode(Cursor(end: tail.end, id: tail.id)).base64EncodedString()
        }
        return ["records":batch.map(render), "nextCursor":next, "hasMore":more, "skippedFileCount":0]
    }

    private func render(_ item: Record) -> Object {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: item.zone) ?? .current
        let parts = calendar.dateComponents([.year,.month,.day], from: item.end)
        return ["id":item.id,"startedAt":fractional.string(from:item.start),"endedAt":fractional.string(from:item.end),
                "localDateKey":String(format:"%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0),
                "timeZoneIdentifier":calendar.timeZone.identifier,"applicationName":item.app,"bundleIdentifier":item.bundle,"source":item.source,"text":item.text]
    }

    private func date(_ field: String, _ args: Object) throws -> Date? {
        guard let text = try string(field, args) else { return nil }
        guard let value = fractional.date(from: text) ?? iso.date(from: text) else { throw Invalid.arguments }
        return value
    }

    private func string(_ field: String, _ args: Object, max: Int = 64) throws -> String? {
        guard let raw = args[field] else { return nil }
        guard let value = raw as? String, value.utf8.count <= max else { throw Invalid.arguments }
        return value
    }

    private func number(_ field: String, _ args: Object, fallback: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = args[field] else { return fallback }
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let value = raw as? Int,
              range.contains(value) else { throw Invalid.arguments }
        return value
    }
}
