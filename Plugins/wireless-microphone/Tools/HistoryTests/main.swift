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
try write([["date":3.0,"application":"Fixture","text":"only this result"],
           ["date":1.0,"application":"Other","text":"not matched"]], archive.appendingPathComponent("revisit.json"))
let request: HistoryService.Object = ["id":17,"method":"tools/call","params":["name":"search_history","arguments":["application":"Fixture","limit":1]]]
let result = service.process(request)?["result"] as? HistoryService.Object
let rows = result?["content"] as? [[String:String]]
precondition(rows?.first?["text"]?.contains("only this result") == true)
precondition(rows?.first?["text"]?.contains("not matched") == false)
try enable(false)
precondition(service.process(request)?["error"] != nil)
try enable(true)
try write([], grants)
precondition(service.process(request)?["error"] != nil)
precondition(service.process(["method":"notifications/initialized"]) == nil)
print("Isolated history query, filtering, plugin disable and live revocation verified.")
