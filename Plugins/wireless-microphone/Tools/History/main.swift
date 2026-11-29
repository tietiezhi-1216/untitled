import CryptoKit
import Darwin
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3, let client = UUID(uuidString: arguments[2]),
      arguments[1].range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]{1,190}$"#, options: .regularExpression) != nil,
      let token = ProcessInfo.processInfo.environment["UNTITLED_HISTORY_TOKEN"], !token.isEmpty, token.utf8.count <= 128 else { exit(2) }
let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("com.untitled.app/Plugins")
let service = HistoryService(plugins: root, plugin: arguments[1], client: client,
                             digest: Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString())
var line = Data(), oversized = false
var block = [UInt8](repeating: 0, count: 4096)
while true {
    let size = read(STDIN_FILENO, &block, block.count)
    if size < 0 && errno == EINTR { continue }
    if size <= 0 { break }
    for byte in block.prefix(size) {
        if byte == 10 {
            if !oversized, let row = (try? JSONSerialization.jsonObject(with: line)) as? HistoryService.Object,
               let answer = service.process(row), var bytes = try? JSONSerialization.data(withJSONObject: answer) {
                bytes.append(10)
                FileHandle.standardOutput.write(bytes)
            }
            line.removeAll(keepingCapacity: true)
            oversized = false
        } else if line.count < 65_536 { line.append(byte) }
        else { oversized = true }
    }
}
