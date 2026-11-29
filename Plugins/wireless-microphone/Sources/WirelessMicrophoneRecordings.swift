import AVFoundation
import Combine
import Foundation
import UntitledPluginSDK

struct XiaomiRecording: Identifiable {
    let url: URL
    let date: Date
    let bytes: Int
    var id: URL { url }
    var seconds: Double { Double(max(0, bytes - 44)) / 32_000 }
}

@MainActor final class WirelessMicrophoneRecordings: ObservableObject {
    @Published private(set) var items: [XiaomiRecording] = []
    @Published private(set) var issue: String?
    @Published private(set) var playing: URL?
    @Published private(set) var enabled = false
    private var directory: URL?
    private var handle: FileHandle?
    private var stage: URL?
    private var written = 0
    private var buffered = Data()
    private var player: AVAudioPlayer?
    private var playbackTask: Task<Void, Never>?
    private static let quota = 256 * 1024 * 1024
    private var remaining = 0

    func configure(_ root: URL) {
        directory = root.appendingPathComponent("Recordings", isDirectory: true)
        enabled = (try? Data(contentsOf: root.appendingPathComponent("save-audio"))) == Data([1])
        refresh()
    }

    func setEnabled(_ value: Bool) throws {
        guard let root = directory?.deletingLastPathComponent() else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data([value ? 1 : 0]).write(to: root.appendingPathComponent("save-audio"), options: .atomic)
        enabled = value
        if !value { finish(save: false) }
    }

    func begin() {
        guard enabled, let directory else { return }
        finish(save: false)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            refresh()
            remaining = Self.quota - items.reduce(0) { $0 + $1.bytes }
            guard items.count < 100, remaining > 32_000 else { throw PluginError.invalid("录音已达本机容量上限。请先导出或删除旧录音。") }
            let url = directory.appendingPathComponent("current.part")
            try Self.header(0).write(to: url, options: .atomic)
            let file = try FileHandle(forWritingTo: url)
            try file.seekToEnd()
            handle = file; stage = url; written = 0
            issue = nil
        } catch { issue = error.localizedDescription; finish(save: false) }
    }

    func append(_ samples: [Int16]) {
        guard handle != nil, !samples.isEmpty else { return }
        if written + buffered.count + samples.count * 2 + 44 > min(remaining, 20_000_000) {
            finish(save: true)
            issue = "单段录音或本机存储已满，已保存收到的部分。"
            return
        }
        samples.withUnsafeBytes { buffered.append(contentsOf: $0) } // Supported macOS machines are little endian.
        if buffered.count >= 16_384 {
            do { try drain() } catch { issue = "无法写入录音。"; finish(save: false) }
        }
    }

    private func drain() throws {
        guard let handle, !buffered.isEmpty else { return }
        try handle.write(contentsOf: buffered)
        written += buffered.count
        buffered.removeAll(keepingCapacity: true)
    }

    func finish(save: Bool) {
        guard let handle, let stage else { return }
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: stage)
            self.handle = nil; self.stage = nil; buffered.removeAll(); written = 0
        }
        guard save, written + buffered.count > 0 else { return }
        do {
            try drain()
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Self.header(written))
            try handle.close()
            let url = stage.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".wav")
            try FileManager.default.moveItem(at: stage, to: url)
            refresh()
        } catch { issue = "无法保存这段录音。" }
    }

    private static func header(_ bytes: Int) -> Data {
        var data = Data()
        func tag(_ value: String) { data.append(contentsOf: value.utf8) }
        func word<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        tag("RIFF"); word(UInt32(36 + bytes)); tag("WAVE"); tag("fmt "); word(UInt32(16))
        word(UInt16(1)); word(UInt16(1)); word(UInt32(16_000)); word(UInt32(32_000)); word(UInt16(2)); word(UInt16(16))
        tag("data"); word(UInt32(bytes))
        return data
    }

    private func refresh() {
        guard let directory, let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey,.creationDateKey,.isRegularFileKey,.isSymbolicLinkKey]) else { return }
        items = files.compactMap { file in
            guard file.pathExtension == "wav", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  let value = try? file.resourceValues(forKeys: [.creationDateKey,.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
                  value.isRegularFile == true, value.isSymbolicLink != true, let size = value.fileSize,
                  size > 44, let date = value.creationDate else { return nil }
            return XiaomiRecording(url: file, date: date, bytes: size)
        }.sorted { $0.date > $1.date }
    }

    func play(_ item: XiaomiRecording) throws {
        stopPlayback()
        guard items.contains(where: { $0.id == item.id }) else { return }
        let player = try AVAudioPlayer(contentsOf: item.url)
        guard player.play() else { throw PluginError.invalid("无法播放这段录音。") }
        self.player = player; playing = item.url
        playbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(player.duration + 0.15))
            if !Task.isCancelled { self?.stopPlayback() }
        }
    }

    func stopPlayback() { playbackTask?.cancel(); playbackTask = nil; player?.stop(); player = nil; playing = nil }

    func delete(_ item: XiaomiRecording) throws {
        guard items.contains(where: { $0.id == item.id }) else { return }
        if playing == item.url { stopPlayback() }
        try FileManager.default.removeItem(at: item.url)
        refresh()
    }
}
