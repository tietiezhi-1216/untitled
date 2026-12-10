import Foundation

/// The pipe is the lifetime of a nonexclusive mapping. Its EOF also releases the
/// per-device native mapping if Untitled exits unexpectedly.
@MainActor final class XiaomiSharedKeySession {
    private let input = Pipe()
    private let output = Pipe()
    private let child = Process()
    private var observation: Task<Void, Never>?

    func start(deviceID: UInt64, didChange: @escaping (Bool) -> Void) throws {
        child.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/UntitledWirelessKeys")
        child.arguments = [String(deviceID)] + XiaomiRemoteButton.keyboardUsages.map { String($0) }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        let reader = output.fileHandleForReading
        observation = Task {
            defer { try? reader.close() }
            do {
                for try await message in reader.bytes.lines {
                    guard !Task.isCancelled else { return }
                    if message == "ready" { didChange(true) }
                }
            } catch {}
            if !Task.isCancelled { didChange(false) }
        }
    }

    func stop() {
        observation?.cancel()
        observation = nil
        try? input.fileHandleForWriting.close()
    }
}
