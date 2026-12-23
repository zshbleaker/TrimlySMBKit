import Foundation
import Testing

/// `Tools/fake-smb-server.py`, one process for each instance, on free ports of
/// its own. See the script for what it serves and what its commands do.
///
/// The server ends with ``stop()``, and by itself when this process dies.
final class FakeServer: Sendable {
    /// Running the server takes a Python process.
    static var isSupported: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Where the server listens for SMB, on 127.0.0.1.
    let port: UInt16
    let controlPort: UInt16

    #if os(macOS)
    private let process: Process
    /// Closing it tells the server to exit.
    private let input: FileHandle

    private init(port: UInt16, controlPort: UInt16, process: Process, input: FileHandle) {
        self.port = port
        self.controlPort = controlPort
        self.process = process
        self.input = input
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    static var script: URL {
        var url = URL(filePath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() } // Support, the target, Tests
        return url.appending(path: "Tools/fake-smb-server.py")
    }

    /// Starts a server and returns once it listens. `arguments` are added to the
    /// script's, `interpreter` is looked up in `PATH`.
    static func start(arguments: [String] = [], interpreter: String = "python3") async throws -> FakeServer {
        // Off the concurrency threads: many tests starting servers at once would
        // block all of them, and with them the tests that measure time.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try launch(arguments: arguments, interpreter: interpreter) })
            }
        }
    }

    private static func launch(arguments: [String], interpreter: String) throws -> FakeServer {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [interpreter, script.path, "--port", "0", "--control", "0", "--exit-with-parent"]
            + arguments
        // Libraries a sanitizer or Xcode inject into the tests are not for Python.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        process.standardInput = input
        process.standardOutput = output
        try process.run()

        let line = readLine(from: output.fileHandleForReading.fileDescriptor, within: .seconds(60))
        let words = line?.split(separator: " ") ?? []
        guard words.count == 3, words[0] == "ready",
              let port = UInt16(words[1]), let controlPort = UInt16(words[2])
        else {
            if line == nil { waitForExit(of: process, at: .now + .seconds(5)) }
            let state = process.isRunning ? "still running" : "exit status \(process.terminationStatus)"
            if process.isRunning { process.terminate() }
            throw Failure(description: "The fake SMB server did not start with '\(interpreter)' (\(state)). "
                + "It needs Python 3.8 or later in PATH; its own complaint, if any, is above.")
        }
        // `Tools/test.sh` looks for this line, to know that protocol tests ran.
        print("fake SMB server listening on port \(port)")
        return FakeServer(
            port: port, controlPort: controlPort, process: process, input: input.fileHandleForWriting
        )
    }

    var processID: pid_t { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    /// What a test run that dies does to the server.
    func closeInput() {
        try? input.close()
    }

    /// Ends the server and waits until its process is gone.
    func stop() {
        closeInput()
        if process.isRunning { process.terminate() }
        Self.waitForExit(of: process, at: .now + .seconds(5))
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        Self.waitForExit(of: process, at: .now + .seconds(5))
    }

    private static func waitForExit(of process: Process, at deadline: ContinuousClock.Instant) {
        while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
    }

    /// The first line of `descriptor`, `nil` if it ends or time runs out first.
    private static func readLine(from descriptor: Int32, within limit: Duration) -> String? {
        let deadline = ContinuousClock.now + limit
        var line: [UInt8] = []
        while ContinuousClock.now < deadline {
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 100) > 0 else { continue }
            var byte: UInt8 = 0
            guard read(descriptor, &byte, 1) == 1 else { return nil }
            if byte == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
            line.append(byte)
        }
        return nil
    }
    #else
    private init() {
        port = 0
        controlPort = 0
    }

    static func start(arguments: [String] = [], interpreter: String = "python3") async throws -> FakeServer {
        throw Failure(description: "The fake SMB server needs macOS.")
    }

    var processID: pid_t { 0 }
    var isRunning: Bool { false }
    func closeInput() {}
    func stop() {}
    #endif

    // MARK: Control

    /// Sends one command and returns the server's one-line answer.
    @concurrent
    func send(_ command: String) async throws -> String {
        let connection = try LoopbackConnection(port: controlPort)
        try connection.send(Array((command + "\n").utf8))
        return try connection.receiveLine()
    }

    /// Requests seen since the last `reset`.
    func counts() async throws -> [String: Int] {
        try JSONDecoder().decode([String: Int].self, from: Data(await send("counts").utf8))
    }

    /// The names that clients asked to open since the last `reset`, in order.
    func openedNames() async throws -> [String] {
        try JSONDecoder().decode([String].self, from: Data(await send("opened").utf8))
    }

    /// Client connections that are open right now.
    func clientCount() async throws -> Int {
        try #require(Int(await send("clients")))
    }

    /// The bytes every file on the server has at `offset`.
    static func content(offset: Int64, count: Int) -> Data {
        var content = Data(capacity: count)
        while content.count < count {
            let start = Int((offset + Int64(content.count)) % Int64(period.count))
            content.append(period[start..<min(start + count - content.count, period.count)])
        }
        return content
    }

    private static let period = Data((0..<1_048_573).map { UInt8(truncatingIfNeeded: $0) })
}

/// A blocking TCP connection to 127.0.0.1.
final class LoopbackConnection {
    private let descriptor: Int32

    init(port: UInt16) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var noSignal: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else {
            throw FakeServer.Failure(description: "Nothing listens on 127.0.0.1:\(port) (errno \(errno)).")
        }
    }

    deinit { close(descriptor) }

    func send(_ bytes: [UInt8]) throws {
        guard write(descriptor, bytes, bytes.count) == bytes.count else {
            throw FakeServer.Failure(description: "Could not write to the fake SMB server (errno \(errno)).")
        }
    }

    func receiveLine() throws -> String {
        var line: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while line.last != UInt8(ascii: "\n") {
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { throw FakeServer.Failure(description: "The fake SMB server hung up.") }
            line += buffer.prefix(count)
        }
        return String(decoding: line.dropLast(), as: UTF8.self)
    }
}

extension Trait where Self == ConditionTrait {
    /// For tests that talk to a ``FakeServer``. `Tools/test.sh` fails when one
    /// of them is skipped on a Mac.
    static var needsFakeServer: Self {
        .enabled(if: FakeServer.isSupported, "the fake SMB server is a Python process, which needs macOS")
    }
}
