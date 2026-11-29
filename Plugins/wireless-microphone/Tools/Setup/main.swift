import AppKit
import Carbon
import Foundation

// Stages only a voice-tool choice. The native plugin validates it with its own permission client.
let args = Array(CommandLine.arguments.dropFirst())
func finish(_ status: String, _ info: [String: Any] = [:]) -> Never {
    var result = info
    result["status"] = status
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data + Data([10]))
    }
    exit(status == "failed" ? 1 : 0)
}
let plugin = "com.untitled.wireless-microphone"
let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("com.untitled.app/Plugins")
let directory = base.appendingPathComponent("Preferences")
let staged = directory.appendingPathComponent(plugin + ".wireless/setup.json")
func object(_ file: URL) -> [String: Any]? {
    guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_000_000,
          let data = try? Data(contentsOf: file) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}
guard let record = object(base.appendingPathComponent(plugin + ".json")), record["isEnabled"] as? Bool == true else {
    finish("not_found", ["reason":"enabled_plugin"])
}
let prefs = object(directory.appendingPathComponent(plugin + ".remote-controls.json")) ?? [:]
let tools = ["doubao":"function", "wechat":"function", "typeless":"functionTap", "audio":"none"]
var requested: String?, source = "xiaomi", automatic = false, verify = false, i = 0
while i < args.count {
    switch args[i] {
    case "--verify": verify = true
    case "--auto": automatic = true
    case "--json": break
    case "--voice-tool":
        i += 1; guard i < args.count, tools[args[i]] != nil else { finish("failed", ["reason":"voice_tool"]) }
        requested = args[i]
    case "--control-source":
        i += 1; guard i < args.count, ["xiaomi","rc001","rc003","mac"].contains(args[i]) else { finish("failed", ["reason":"control_source"]) }
        source = args[i]
    default: finish("failed", ["reason":"unknown_option"])
    }
    i += 1
}
if verify {
    finish("verified", ["staged":object(staged) != nil, "voiceShortcut":prefs["voiceShortcut"] as? String ?? "function",
                         "hasRememberedRemote":(prefs["rememberedDevices"] as? [[String:Any]])?.isEmpty == false,
                         "hardwareVerified":false])
}
guard automatic || requested != nil else { finish("needs_choice", ["voiceTools":tools.keys.sorted()]) }
if source != "mac", (prefs["rememberedDevices"] as? [[String:Any]])?.isEmpty != false { finish("not_found", ["reason":"remembered_remote"]) }
if automatic, requested == nil {
    var installed: [String] = []
    for (tool, id) in [("doubao","com.bytedance.inputmethod.doubaoime.pinyin"),("wechat","com.tencent.inputmethod.wetype.pinyin")] {
        let filter = [kTISPropertyInputSourceID as String:id] as CFDictionary
        if let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue(), CFArrayGetCount(sources) > 0 { installed.append(tool) }
    }
    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "now.typeless.desktop") != nil { installed.append("typeless") }
    if installed.count == 1 { requested = installed[0] }
}
guard let requested, let trigger = tools[requested] else { finish("needs_choice", ["voiceTools":tools.keys.sorted()]) }
do {
    try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    try JSONSerialization.data(withJSONObject: ["version":1,"trigger":trigger,"tool":requested,"source":source]).write(to: staged, options: .atomic)
    finish("configured", ["staged":true,"voiceTool":requested,"remaining":["apply_in_connection_and_voice","test_physical_input"]])
} catch { finish("failed", ["reason":"write_staged_configuration"]) }
