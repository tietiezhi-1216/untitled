import Foundation

// Each archive query rechecks the installed plugin and client grant, including for already-open pipes.
struct HistoryService {
    let plugins: URL
    let plugin: String
    let client: UUID
    let digest: String
    typealias Object = [String: Any]
    enum Failure: Error { case denied }

    func json(_ url: URL, limit: Int) throws -> Any {
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= limit else { throw Failure.denied }
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    }

    func rows() throws -> [Object] {
        let record = try json(plugins.appendingPathComponent(plugin + ".json"), limit: 8_000_000) as? Object
        guard record?["isEnabled"] as? Bool == true, let manifest = record?["manifest"] as? Object,
              manifest["id"] as? String == plugin, (manifest["actions"] as? [String])?.contains("shareWirelessMicrophone") == true
        else { throw Failure.denied }
        let archive = plugins.appendingPathComponent("Preferences").appendingPathComponent(plugin + ".wireless")
        guard let clients = try json(archive.appendingPathComponent("clients.json"), limit: 32_768) as? [Object],
              clients.contains(where: { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == client && $0["digest"] as? String == digest })
        else { throw Failure.denied }
        let file = archive.appendingPathComponent("revisit.json")
        if !FileManager.default.fileExists(atPath: file.path) { return [] }
        return try json(file, limit: 10_000_000) as? [Object] ?? []
    }

    func process(_ request: Object) -> Object? {
        guard let id = request["id"] else { return nil }
        func rpcError(_ code: Int, _ text: String) -> Object {
            ["jsonrpc":"2.0", "id":id, "error":["code":code, "message":text]]
        }
        let result: Object
        switch request["method"] as? String {
        case "initialize":
            let versions = ["2025-11-25","2025-06-18","2025-03-26","2024-11-05"]
            let wanted = (request["params"] as? Object)?["protocolVersion"] as? String ?? ""
            result = ["protocolVersion":versions.contains(wanted) ? wanted : versions[0], "capabilities":["tools":Object()],
                      "serverInfo":["name":"untitled-wireless-history", "version":"1.0.0"]]
        case "ping": result = [:]
        case "tools/list":
            let properties: Object = ["query":["type":"string"], "application":["type":"string"],
                                      "limit":["type":"integer","minimum":1,"maximum":50], "offset":["type":"integer","minimum":0]]
            result = ["tools":[["name":"search_history","description":"Search local opt-in dictation history, newest first.",
                                "inputSchema":["type":"object","properties":properties,"additionalProperties":false],
                                "annotations":["readOnlyHint":true]]]]
        case "tools/call":
            guard let params = request["params"] as? Object, params["name"] as? String == "search_history" else { return rpcError(-32602,"Unknown history tool") }
            let args = params["arguments"] as? Object ?? [:]
            let query = args["query"] as? String ?? "", app = args["application"] as? String ?? ""
            let limit = args["limit"] as? Int ?? 20, offset = args["offset"] as? Int ?? 0
            guard (1...50).contains(limit), (0...500).contains(offset), query.utf8.count <= 512, app.utf8.count <= 256 else { return rpcError(-32602,"Invalid search arguments") }
            do {
                let formatter = ISO8601DateFormatter()
                let matches: [Object] = try rows().compactMap { item in
                    guard let text = item["text"] as? String, let application = item["application"] as? String,
                          let date = item["date"] as? Double, query.isEmpty || text.localizedCaseInsensitiveContains(query),
                          app.isEmpty || application.localizedCaseInsensitiveContains(app) else { return nil }
                    return ["date":formatter.string(from: Date(timeIntervalSinceReferenceDate: date)), "application":application, "text":text]
                }
                let payload = try JSONSerialization.data(withJSONObject: Array(matches.dropFirst(offset).prefix(limit)), options: [.sortedKeys])
                result = ["content":[["type":"text","text":String(decoding: payload, as: UTF8.self)]]]
            } catch { return rpcError(-32001,"History access is unavailable or revoked") }
        default: return rpcError(-32601,"Method not found")
        }
        return ["jsonrpc":"2.0", "id":id, "result":result]
    }
}
