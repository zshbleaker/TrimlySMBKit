import Foundation

/// `Tools/fake-smb-server.py` on free ports, for the tests of this target.
final class ProbeServerProcess {
    struct DidNotStart: Error {}

    static var isSupported: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    let port: UInt16

    #if os(macOS)
    private let process = Process()

    init(arguments: [String] = []) throws {
        var script = URL(filePath: #filePath)
        for _ in 0..<3 { script.deleteLastPathComponent() } // the target, Tests, the package
        script.append(path: "Tools/fake-smb-server.py")

        let input = Pipe(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", script.path, "--port", "0", "--control", "0", "--exit-with-parent"] + arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        process.standardInput = input
        process.standardOutput = output
        try process.run()

        // One line, "ready PORT CONTROL", or nothing if the script fails.
        let words = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).split(separator: " ")
        guard words.count == 3, let port = UInt16(words[1]) else {
            process.terminate()
            throw DidNotStart()
        }
        self.port = port
        // `Tools/test.sh` looks for this line, to know that protocol tests ran.
        print("fake SMB server listening on port \(port)")
    }

    func stop() {
        process.terminate()
        // Not `waitUntilExit()`, which can miss the exit on a thread without a
        // run loop and then never return.
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
    #else
    init(arguments: [String] = []) throws { throw DidNotStart() }
    func stop() {}
    #endif
}
