import Darwin
import Foundation
import UntitledPluginSDK

/// One supervised core. Configuration is streamed through a pipe, never put in process arguments or files.
@MainActor package final class SingBoxKernel {
    private struct Child {
        let id: UUID
        let process: Process
        let input: FileHandle
        var stopping = false
    }
    private var child: Child?
    var didExit: (() -> Void)?

    package init() {}
    package var isRunning: Bool { child?.process.isRunning == true }

    private static let supervisor = #"""
        IFS= read -r config || exit 1
        exec 3<&0
        "$1" run -c /dev/stdin < <(printf '%s\n' "$config") 3<&- &
        core=$!
        unset config
        (
            IFS= read -r _ <&3
            kill -TERM "$core" 2>/dev/null || exit 0
            /bin/sleep 2
            kill -KILL "$core" 2>/dev/null || :
        ) &
        watchdog=$!
        exec 3<&-
        wait "$core"
        result=$?
        kill "$watchdog" 2>/dev/null || :
        wait "$watchdog" 2>/dev/null || :
        exit "$result"
        """#

    static var installedExecutable: URL? {
        ["/opt/homebrew/bin/sing-box", "/usr/local/bin/sing-box"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }.map { URL(fileURLWithPath: $0) }
    }

    package func start(configuration: Data, executable: URL, directory: URL) async throws {
        try await start(configuration: configuration, executable: executable, directory: directory, controller: nil)
    }

    func start(configuration: Data, executable: URL, directory: URL, controller: SingBoxNodeEndpoint?,
               lan: SingBoxLANInterface? = nil) async throws {
        try Task.checkCancellation()
        guard child == nil, Self.canBind() else {
            throw PluginError.invalid("本地端口 18178 已被占用，请关闭占用该端口的应用后重试。")
        }
        if let lan, !Self.canBind(ipv4: lan.ipv4) {
            throw PluginError.invalid("无法监听所选局域网地址的 18178 端口。请确认网卡地址未变、端口未被占用，或关闭共享重试。")
        }
        let id = UUID()
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw PluginError.invalid("无法建立内核输入通道，请重试。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["--noprofile", "--norc", "-c", Self.supervisor, "sing-box-supervisor", executable.path]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.didTerminate(id) }
        }
        do { try process.run() }
        catch { throw PluginError.invalid("无法启动 sing-box。请检查 Homebrew 安装后重试。") }
        child = Child(id: id, process: process, input: writer)
        do {
            var line = configuration
            line.append(0x0A)
            try writer.write(contentsOf: line)
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(10)
            while clock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                guard child?.id == id, process.isRunning else { break }
                if Self.isListening(), controller.map({ Self.isListening(port: $0.port) }) ?? true, process.isRunning { return }
            }
            throw Self.startFailure
        } catch {
            if child?.id == id { stop() }
            if error is CancellationError { throw error }
            throw Self.startFailure
        }
    }

    private static var startFailure: PluginError {
        .invalid("sing-box 未能在 18178 就绪。请检查配置与已安装内核的版本是否兼容，并确认端口空闲。")
    }

    package func stop() {
        guard let child, !child.stopping else { return }
        self.child?.stopping = true
        // EOF also triggers the watchdog if the host is force-quit or crashes.
        try? child.input.close()
    }

    @discardableResult package func waitForStop() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        while let child {
            if !child.process.isRunning { didTerminate(child.id); return true }
            if Task.isCancelled || ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func didTerminate(_ id: UUID) {
        guard let child, child.id == id else { return }
        try? child.input.close()
        self.child = nil
        if !child.stopping { didExit?() }
    }

    static func nodeEndpoint() throws -> SingBoxNodeEndpoint {
        if let port = socketAddress(port: 0, { fd, address, size -> UInt16 in
            guard bind(fd, address, size) == 0 else { return 0 }
            var bound = sockaddr_in(), length = size
            let result = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            return result == 0 ? UInt16(bigEndian: bound.sin_port) : 0
        }), port != 0, port != SingBoxConfiguration.port { return SingBoxNodeEndpoint(port: port) }
        throw PluginError.invalid("无法分配本地节点控制端口，请重试。")
    }

    private static func socketAddress<T>(port: UInt16 = SingBoxConfiguration.port, ipv4: UInt32 = 0x7F00_0001, _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = ipv4.bigEndian
        let size = socklen_t(address.sin_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body(fd, $0, size) }
        }
    }

    private static func canBind(ipv4: UInt32 = 0x7F00_0001) -> Bool {
        socketAddress(ipv4: ipv4) { fd, address, size in
            var reuse: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return false }
            return bind(fd, address, size) == 0
        } ?? false
    }

    private static func isListening(port: UInt16 = SingBoxConfiguration.port) -> Bool {
        socketAddress(port: port) { fd, address, size in
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
            if connect(fd, address, size) == 0 { return true }
            guard errno == EINPROGRESS else { return false }
            var probe = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
            return poll(&probe, 1, 5) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
        } ?? false
    }
}
