import Foundation
import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("Fake SMB server", .timeLimit(.minutes(2)))
struct FakeServerTests {
    /// The header of an SMB 2 NEGOTIATE, behind its transport length.
    private var negotiate: [UInt8] {
        var header = [UInt8](repeating: 0, count: 64)
        header.replaceSubrange(0..<6, with: [0xFE, 0x53, 0x4D, 0x42, 64, 0])
        return [0, 0, 0, 64] + header
    }

    @Test("two servers run side by side, each counting its own requests", .needsFakeServer)
    func sideBySide() async throws {
        async let starting = FakeServer.start()
        async let another = FakeServer.start()
        let (first, second) = try await (starting, another)
        defer {
            first.stop()
            second.stop()
        }
        #expect(Set([first.port, first.controlPort, second.port, second.controlPort]).count == 4)

        let client = try LoopbackConnection(port: first.port)
        try client.send(negotiate)
        try await waitUntil { try await first.counts()["NEGOTIATE"] == 1 }
        #expect(try await first.counts() == ["MESSAGES": 1, "NEGOTIATE": 1])
        #expect(try await first.clientCount() == 1)
        #expect(try await second.counts().isEmpty)
        #expect(try await second.clientCount() == 0)

        #expect(try await first.send("reset") == "ok")
        #expect(try await first.counts().isEmpty)
        withExtendedLifetime(client) {}
    }

    @Test("options for the script are passed on", .needsFakeServer)
    func arguments() async throws {
        let server = try await FakeServer.start(arguments: ["--max-read", "65536"])
        defer { server.stop() }
        #expect(try await server.send("maxread") == "65536")
    }

    @Test("a file can hold the bytes of a local file", .needsFakeServer)
    func localContent() async throws {
        let local = URL.temporaryDirectory.appending(path: "fake-content-\(UUID().uuidString)")
        // More than one READ, and nothing like the pattern of the other files.
        let content = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 / 1_000) })
        try content.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }
        let server = try await FakeServer.start(arguments: ["--content", "real.bin=\(local.path)"])
        defer { server.stop() }
        let client = server.client()
        defer { client.close() }

        let file = try await client.open("share/folder/real.bin")
        #expect(file.size == Int64(content.count))
        let isSame = try await file.read(0..<file.size) == content
        #expect(isSame)
        let other = try await client.open("share/other.bin")
        try await other.expectContent(at: 500_000, count: 100)
    }

    @Test("stopping a server ends its process", .needsFakeServer)
    func stopEndsTheProcess() async throws {
        let server = try await FakeServer.start()
        #expect(server.isRunning)
        server.stop()
        #expect(!server.isRunning)
        #expect(kill(server.processID, 0) == -1)
    }

    @Test("a server whose test run is gone ends by itself", .needsFakeServer)
    func exitsWhenItsInputCloses() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        server.closeInput()
        try await waitUntil { !server.isRunning }
    }

    @Test("a missing interpreter fails with its name", .needsFakeServer)
    func missingPython() async throws {
        let failure = await #expect(throws: FakeServer.Failure.self) {
            _ = try await FakeServer.start(interpreter: "python-that-is-not-there")
        }
        #expect(failure?.description.contains("python-that-is-not-there") == true)
        #expect(failure?.description.contains("127") == true)
    }

    @Test("every file holds its own offset, repeating after a prime period")
    func content() {
        #expect(FakeServer.content(offset: 0, count: 3) == Data([0, 1, 2]))
        #expect(FakeServer.content(offset: 255, count: 2) == Data([255, 0]))
        #expect(FakeServer.content(offset: 1_048_572, count: 3) == Data([0xFC, 0, 1]))
    }
}
