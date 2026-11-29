import Foundation

let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: root) }
let id = "example.fixture.remote", client = UUID()
let archive = root.appendingPathComponent("Preferences/" + id + ".wireless")
try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
let service = HistoryService(plugins: root, plugin: id, client: client, digest: "fixture-digest")
func write(_ value: Any, _ file: URL) throws {
    try JSONSerialization.data(withJSONObject: value).write(to: file, options: .atomic)
}
let plugin = root.appendingPathComponent(id + ".json")
func enable(_ value: Bool) throws {
    try write(["isEnabled":value, "manifest":["id":id,"actions":["shareWirelessMicrophone"]]], plugin)
}
let grants = archive.appendingPathComponent("clients.json")
try enable(true)
try write([["id":client.uuidString, "digest":"fixture-digest"]], grants)
try write([["id":UUID().uuidString,"date":3.0,"startedAt":2.0,"application":"Fixture","bundleIdentifier":"example.editor","text":"only this result"],
           ["id":UUID().uuidString,"date":1.0,"application":"Other","text":"not matched"]], archive.appendingPathComponent("revisit.json"))
func query(_ name: String, _ args: HistoryService.Object = [:]) -> HistoryService.Object? {
    let raw = service.process(["id":23,"method":"tools/call","params":["name":name,"arguments":args]])
    return (raw?["result"] as? HistoryService.Object)?["structuredContent"] as? HistoryService.Object
}
let apps = query("list_transcript_apps")?["applications"] as? [HistoryService.Object]
precondition(apps?.count == 2 && apps?.first?["text"] == nil && apps?.first?["bundleIdentifier"] as? String == "example.editor")
let firstPage = query("query_transcripts", ["limit":1,"order":"ascending"])
let cursor = firstPage?["nextCursor"] as? String
precondition(cursor != nil && firstPage?["hasMore"] as? Bool == true)
let secondPage = query("query_transcripts", ["limit":1,"order":"ascending","cursor":cursor!])
let matches = secondPage?["records"] as? [HistoryService.Object]
precondition(matches?.first?["text"] as? String == "only this result" && secondPage?["hasMore"] as? Bool == false)
let period = query("query_transcripts", ["startedAtOrAfter":"2001-01-01T00:00:01.500Z","endedAtBefore":"2001-01-01T00:00:04Z","bundleIdentifiers":["example.editor"]])
precondition((period?["records"] as? [HistoryService.Object])?.count == 1)
precondition(query("query_transcripts", ["cursor":"invalid"]) == nil)
let request: HistoryService.Object = ["id":17,"method":"tools/call","params":["name":"search_history","arguments":["application":"Fixture","limit":1]]]
let result = service.process(request)?["result"] as? HistoryService.Object
let rows = result?["content"] as? [[String:String]]
precondition(rows?.first?["text"]?.contains("only this result") == true)
precondition(rows?.first?["text"]?.contains("not matched") == false)
try enable(false)
precondition(service.process(request)?["error"] != nil)
precondition(query("list_transcript_apps") == nil && query("query_transcripts") == nil)
try enable(true)
try write([], grants)
precondition(service.process(request)?["error"] != nil)
precondition(service.process(["method":"notifications/initialized"]) == nil)
print("Isolated history query, filtering, plugin disable and live revocation verified.")
