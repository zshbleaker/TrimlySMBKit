import Foundation
import Testing
import TrimlySMBKit
@testable import SMBProbeCore
@testable import smbprobe

/// The scenarios and `get` against the fake server, briefly: that they measure
/// what they say, not how fast this machine is.
@Suite("Measuring the fake server", .serialized, .timeLimit(.minutes(3)))
struct ScenarioTests {
    private func runner(
        _ server: ProbeServerProcess, path: SMBPath = "share/media/clip 00.mov", seconds: Double = 1
    ) -> ProbeRunner {
        ProbeRunner(
            server: ProbeServer(
                host: "127.0.0.1", port: server.port,
                credentials: SMBCredentials(user: "someone", password: "secret")
            ),
            path: path, settings: ProbeSettings(seconds: seconds, megabitsPerSecond: 40)
        )
    }

    @Test(
        "each scenario gives its metrics", .enabled(if: ProbeServerProcess.isSupported),
        arguments: [
            (ProbeScenario.connect, ["median", "worst", "connects"]),
            (.sequential, ["throughput", "read window"]),
            (.random, [
                "1 at a time, median", "1 at a time, p95", "1 at a time, rate",
                "16 at a time, median", "16 at a time, p95", "16 at a time, rate",
            ]),
            (.seek, ["median", "worst", "stream", "jumps"]),
            (.mixed, ["stream", "thumbnail, median", "thumbnail, worst", "thumbnails"]),
            (.files, ["listing", "first file", "last file", "total", "files"]),
            (.playback, ["start", "resume after jump", "stalls", "stalled", "smallest buffer"]),
        ]
    )
    func metrics(scenario: ProbeScenario, names: [String]) async throws {
        // 20 ms and 40 MB/s, so that no number can come out as nothing.
        let server = try ProbeServerProcess(arguments: ["--rtt", "20", "--rate", "40"])
        defer { server.stop() }
        // Playing has to go on for a second on either side of the jump before the
        // buffer is judged, and a slow machine takes long to start.
        let runner = runner(server, seconds: scenario == .playback ? 8 : 1)
        let file = try await runner.check()
        let result = try await runner.run(scenario, on: file)

        #expect(result.failure == nil)
        #expect(result.note == nil)
        #expect(result.metrics.map(\.name) == names)
        for metric in result.metrics where !["stalls", "stalled"].contains(metric.name) {
            #expect(metric.value > 0, "\(metric.name) is \(metric.value)")
        }
        if scenario == .files { #expect(result["files"]?.value == 20) }
        if scenario == .playback { #expect(result["stalls"]?.value == 0) }
        if scenario == .sequential {
            let throughput = try #require(result["throughput"]?.value)
            #expect(throughput < 44, "faster than the link")
        }
    }

    @Test("a link too slow to start playing is said, not measured", .enabled(if: ProbeServerProcess.isSupported))
    func tooSlow() async throws {
        let server = try ProbeServerProcess(arguments: ["--rate", "1"])
        defer { server.stop() }
        // 40 Mbit/s are 5 MB a second, so the first two seconds take 10.
        let runner = runner(server, seconds: 3)
        let file = try await runner.check()
        let result = try await runner.run(.playback, on: file)

        #expect(result.failure == nil)
        #expect(result.note == "Playing did not start before the jump. Playing did not go on after the jump.")
        #expect(result.metrics.map(\.name) == ["stalls", "stalled"])
    }

    @Test("a file that cannot be read is one error", .enabled(if: ProbeServerProcess.isSupported))
    func errors() async throws {
        let server = try ProbeServerProcess()
        defer { server.stop() }
        await #expect(throws: SMBError.self) {
            try await runner(server, path: "share/missing.mov").check()
        }
        // Found, but every read of it fails.
        let broken = runner(server, path: "share/bad.mov")
        let result = try await broken.run(.sequential, on: broken.check())
        #expect(result.failure == "The server could not complete the request.")
        #expect(result.metrics.isEmpty)
    }

    @Test("a cancelled run ends at once and reports nothing", .enabled(if: ProbeServerProcess.isSupported))
    func cancellation() async throws {
        let server = try ProbeServerProcess()
        defer { server.stop() }
        let runner = runner(server, path: "share/stuck.mov", seconds: 60)
        let file = try await runner.check()
        let task = Task { try await runner.run(.sequential, on: file) }
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("get copies a file as it is, and keeps the old one when it fails", .enabled(if: ProbeServerProcess.isSupported))
    func download() async throws {
        let server = try ProbeServerProcess(arguments: ["--size", "3000001"])
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appending(path: "smbprobe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "copy.mov").path
        let client = SMBClient(host: "127.0.0.1", port: server.port, pool: SMBConnectionPool(log: .disabled))
        defer { client.close() }

        try await SMBProbe.download("share/video.mov", to: target, replacing: false, client)
        let expected = Data((0..<3_000_001).map { UInt8(truncatingIfNeeded: $0 % 1_048_573) })
        let isSame = FileManager.default.contents(atPath: target) == expected
        #expect(isSame)

        await #expect(throws: CommandError.self) {
            try await SMBProbe.download("share/video.mov", to: target, replacing: false, client)
        }
        await #expect(throws: SMBError.self) {
            try await SMBProbe.download("share/eof.mov", to: target, replacing: true, client)
        }
        #expect(FileManager.default.contents(atPath: target)?.count == expected.count)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["copy.mov"])
    }
}
