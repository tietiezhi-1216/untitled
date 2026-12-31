import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import JavaScriptCore
import Security
import zlib

@main
private enum LXMusicSourceHelper {
    static func main() {
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true else {
            exit(1)
        }
        let monitor = memoryMonitor()
        defer { monitor.cancel() }

        var input = Input()
        guard let packet = try? input.line(wait: -1),
              let data = packet.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.script.utf8.count <= 2 * 1024 * 1024,
              let context = JSContext() else { return }

        let persistent = payload.operation == "session"
        if !persistent {
            // Keep limits active even if the host exits unexpectedly for one-shot runs.
            alarm(60)
            var cpuLimit = rlimit(rlim_cur: 30, rlim_max: 30)
            guard setrlimit(RLIMIT_CPU, &cpuLimit) == 0 else { exit(1) }
        }

        let post: @convention(block) (String) -> Void = { line in
            guard line.utf8.count <= 512 * 1024 else { exit(1) }
            try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
        }
        let utility: @convention(block) (String, String, String, String, String) -> String? = Utility.run
        let start = DispatchTime.now().uptimeNanoseconds
        let clock: @convention(block) () -> Double = {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        var evaluationFailed = false
        context.exceptionHandler = { _, _ in evaluationFailed = true }
        guard let shim = context.evaluateScript(lxMusicSourceShim)?.call(withArguments: [
            post, utility, clock, scriptInfo(payload.script),
        ]) else { return }
        // Parse operation fields into the JS realm before loading user code.
        let operation = ["operation": payload.operation, "platform": payload.platform ?? "",
                         "quality": payload.quality ?? "", "musicInfo": payload.musicInfo ?? "{}"]
        guard let arguments = try? JSONEncoder().encode(operation) else { return }
        _ = shim.invokeMethod("initialize", withArguments: [String(decoding: arguments, as: UTF8.self)])
        _ = context.evaluateScript(payload.script)
        if !evaluationFailed { _ = shim.invokeMethod("start", withArguments: []) }
        while !evaluationFailed && shim.invokeMethod("done", withArguments: [])?.toBool() == false {
            let wait = shim.invokeMethod("tick", withArguments: [])?.toInt32() ?? -1
            if evaluationFailed || shim.invokeMethod("done", withArguments: [])?.toBool() != false { break }
            do {
                if let packet = try input.line(wait: wait) {
                    _ = shim.invokeMethod("dispatch", withArguments: [packet])
                }
            } catch { return }
        }
        if evaluationFailed { post(#"{"kind":"error","code":"script"}"#) }
    }

    private struct Payload: Decodable {
        let operation: String
        let script: String
        let platform: String?
        let quality: String?
        let musicInfo: String?
    }

    private static func scriptInfo(_ script: String) -> [String: String] {
        var result = ["rawScript": script]
        for key in ["name", "description", "version", "author", "homepage"] { result[key] = "" }
        let prefix = script.prefix(4096).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard prefix.hasPrefix("/**"), let end = prefix.range(of: "*/") else { return result }
        let start = prefix.index(prefix.startIndex, offsetBy: 3)
        guard start <= end.lowerBound else { return result }
        for line in prefix[start..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*")))
            guard trimmed.hasPrefix("@"), let space = trimmed.firstIndex(where: \.isWhitespace) else { continue }
            let key = String(trimmed[trimmed.index(after: trimmed.startIndex)..<space])
            if key != "rawScript", result[key] != nil {
                result[key] = trimmed[space...].trimmingCharacters(in: .whitespaces)
            }
        }
        return result
    }

    private static func memoryMonitor() -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(250))
        timer.setEventHandler {
            var information = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &information) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            if status == KERN_SUCCESS && information.phys_footprint > 192 * 1024 * 1024 { _exit(1) }
        }
        timer.resume()
        return timer
    }

    private struct Input {
        enum Failure: Error { case closed }
        private var buffer = Data()

        mutating func line(wait: Int32) throws -> String? {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[..<end], as: UTF8.self)
                    buffer.removeSubrange(...end)
                    return line
                }
                guard buffer.count < 4 * 1024 * 1024 else { throw Failure.closed }
                var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let result = poll(&descriptor, 1, wait)
                if result == 0 { return nil }
                if result < 0 && errno == EINTR { continue }
                guard result > 0 else { throw Failure.closed }
                var bytes = [UInt8](repeating: 0, count: 16 * 1024)
                let count = read(STDIN_FILENO, &bytes, bytes.count)
                guard count > 0 else { throw Failure.closed }
                buffer.append(contentsOf: bytes.prefix(count))
            }
        }
    }

    private enum Utility {
        static let limit = 256 * 1024

        static func run(_ action: String, _ input: String, _ first: String, _ second: String, _ third: String) -> String? {
            switch action {
            case "encode": return encode(input, format: first)?.base64EncodedString()
            case "md5":
                guard input.utf8.count <= limit else { return nil }
                return hexadecimal(Data(Insecure.MD5.hash(data: Data(input.utf8))))
            case "random":
                guard let count = Int(input), (0...limit).contains(count) else { return nil }
                var bytes = Data(count: count)
                if count > 0 {
                    guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }) == errSecSuccess else { return nil }
                }
                return bytes.base64EncodedString()
            default:
                guard input.utf8.count <= (limit + 2) / 3 * 4,
                      let bytes = Data(base64Encoded: input), bytes.count <= limit else { return nil }
                switch action {
                case "decode": return decode(bytes, format: first)
                case "aes": return aes(bytes, mode: first, key: second, iv: third)?.base64EncodedString()
                case "rsa": return rsa(bytes, publicKey: first)?.base64EncodedString()
                case "inflate", "deflate": return zlib(bytes, decompress: action == "inflate")?.base64EncodedString()
                default: return nil
                }
            }
        }

        private static func encode(_ input: String, format: String) -> Data? {
            guard input.utf8.count <= limit else { return nil }
            switch format.lowercased() {
            case "utf8", "utf-8": return Data(input.utf8)
            case "ascii", "latin1", "binary": return Data(input.utf16.map { UInt8(truncatingIfNeeded: $0) })
            case "hex":
                let bytes = Array(input.utf8)
                var decoded = Data()
                for pair in stride(from: 0, to: max(0, bytes.count - 1), by: 2) {
                    guard let high = hexDigit(bytes[pair]), let low = hexDigit(bytes[pair + 1]) else { break }
                    decoded.append(high << 4 | low)
                }
                return decoded
            case "base64", "base64url":
                let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
                let text = input.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                var valid = text.utf8.prefix(while: { $0 != 61 }).filter { alphabet.contains($0) }
                if valid.count % 4 == 1 { valid.removeLast() }
                valid.append(contentsOf: repeatElement(61, count: (4 - valid.count % 4) % 4))
                return Data(base64Encoded: Data(valid))
            default: return nil
            }
        }

        private static func decode(_ bytes: Data, format: String) -> String? {
            switch format.lowercased() {
            case "utf8", "utf-8": return String(decoding: bytes, as: UTF8.self)
            case "ascii": return String(decoding: bytes.map { $0 & 127 }, as: UTF8.self)
            case "latin1", "binary": return String(decoding: bytes.map { UInt16($0) }, as: UTF16.self)
            case "hex": return hexadecimal(bytes)
            case "base64": return bytes.base64EncodedString()
            case "base64url":
                return bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            default: return nil
            }
        }

        private static func hexadecimal(_ bytes: Data) -> String {
            let digits = Array("0123456789abcdef".utf8)
            return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
        }

        private static func hexDigit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 65...70: byte - 55
            case 97...102: byte - 87
            default: nil
            }
        }

        private static func aes(_ bytes: Data, mode: String, key: String, iv: String) -> Data? {
            let parts = mode.lowercased().split(separator: "-")
            guard parts.count == 3, parts[0] == "aes", let bits = Int(parts[1]), [128, 192, 256].contains(bits),
                  let key = Data(base64Encoded: key), key.count == bits / 8,
                  let iv = Data(base64Encoded: iv) else { return nil }
            let options: CCOptions
            switch parts[2] {
            case "cbc" where iv.count == kCCBlockSizeAES128: options = CCOptions(kCCOptionPKCS7Padding)
            case "ecb" where iv.isEmpty: options = CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode)
            default: return nil
            }
            var output = Data(count: bytes.count + kCCBlockSizeAES128)
            let size = output.count
            var written = 0
            let result = key.withUnsafeBytes { rawKey in
                iv.withUnsafeBytes { rawIV in
                    bytes.withUnsafeBytes { input in
                        output.withUnsafeMutableBytes { destination in
                            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), options, rawKey.baseAddress, key.count,
                                    rawIV.baseAddress, input.baseAddress, bytes.count, destination.baseAddress, size, &written)
                        }
                    }
                }
            }
            return result == kCCSuccess && written <= limit ? output.prefix(written) : nil
        }

        private static func rsa(_ bytes: Data, publicKey: String) -> Data? {
            guard publicKey.utf8.count <= 8192 else { return nil }
            let encoded = publicKey.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
            guard let keyData = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else { return nil }
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
            guard let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, nil) else { return nil }
            return SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, bytes as CFData, nil) as Data?
        }

        private static func zlib(_ bytes: Data, decompress: Bool) -> Data? {
            var result = Data(count: limit)
            var written = uLongf(limit)
            let status = bytes.withUnsafeBytes { input in
                result.withUnsafeMutableBytes { output in
                    if decompress {
                        return uncompress(output.bindMemory(to: Bytef.self).baseAddress, &written,
                                          input.bindMemory(to: Bytef.self).baseAddress, uLong(bytes.count))
                    }
                    return compress2(output.bindMemory(to: Bytef.self).baseAddress, &written,
                                     input.bindMemory(to: Bytef.self).baseAddress, uLong(bytes.count), Z_DEFAULT_COMPRESSION)
                }
            }
            return status == Z_OK ? result.prefix(Int(written)) : nil
        }
    }
}
