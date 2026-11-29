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
            result = ["tools": TranscriptQueries.tools]
        case "tools/call":
            guard let params = request["params"] as? Object, let name = params["name"] as? String,
                  TranscriptQueries.tools.contains(where: { $0["name"] as? String == name }),
                  params["arguments"] == nil || params["arguments"] is Object else { return rpcError(-32602,"Invalid tool request") }
            do {
                result = try TranscriptQueries(rows: rows()).call(name, params["arguments"] as? Object ?? [:])
            } catch is TranscriptQueries.Invalid { return rpcError(-32602,"Invalid history query") }
            catch { return rpcError(-32001,"History access is unavailable or revoked") }
        default: return rpcError(-32601,"Method not found")
        }
        return ["jsonrpc":"2.0", "id":id, "result":result]
    }
}
