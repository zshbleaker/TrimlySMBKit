import Foundation
import Testing
@testable import TrimlySMBKit

/// What becomes of reads when a file, a login or a connection fails.
@Suite("Reads that go wrong", .timeLimit(.minutes(2)), .needsFakeServer)
struct SMBMediaFailureTests {
    private func code(_ file: SMBFile, _ range: Range<Int64> = 0..<1_000) async -> SMBError.Code? {
        do throws(SMBError) { _ = try await file.read(range) } catch { return error.code }
        return nil
    }

    // MARK: One file

    @Test("a file that cannot be read does not disturb another one", arguments: [
        ("bad.mov", SMBError.Code.failed), ("eof.mov", .truncated),
    ])
    func failingFile(name: String, expected: SMBError.Code) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (healthy, failing) = try await (client.open(known: "clip.mov"), client.open(known: name))
        try await healthy.prepare()
        _ = try await server.send("reset")
        let copying = Task { try await healthy.expectContent(at: 0, count: 48 << 20) }
        for _ in 0..<5 { #expect(await code(failing) == expected) }
        #expect(await code(failing, 0..<4 << 20) == expected)
        try await copying.value
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == nil, "the shared connection was replaced")
        #expect(counts["CREATE"] == 1, "only the failing file had to open")
    }

    @Test("a missing file fails by itself")
    func missingFile() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (healthy, missing) = try await (client.open(known: "clip.mov"), client.open(known: "missing.mov"))
        try await healthy.expectContent(at: 0, count: 100)
        #expect(await code(missing) == .notFound)
        try await healthy.expectContent(at: 0, count: 100)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// libsmb2 can follow a link by itself. Its target would then be cut to the
    /// length of the link: a copy of a few bytes that looks complete.
    @Test("a link that is taken for a file is not followed")
    func link() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let item = SMBItem(path: "share/folder/link.mov", kind: .file, size: 8)
        #expect(await code(try await server.client().open(item)) == .symbolicLink)
    }

    @Test("a handle the server dropped is opened again, for its file only")
    func droppedHandle() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (kept, dropped) = try await (client.open(known: "kept.mov"), client.open(known: "dropped.mov"))
        try await kept.expectContent(at: 0, count: 1_000)
        try await dropped.expectContent(at: 0, count: 1_000)
        _ = try await server.send("reset")
        _ = try await server.send("expire dropped.mov")
        // Several READs find out at once.
        try await dropped.expectContent(at: 500, count: 2 << 20)
        try await kept.expectContent(at: 500, count: 1_000)
        let counts = try await server.counts()
        #expect(counts["CREATE"] == 1)
        #expect(counts["NEGOTIATE"] == nil)
    }

    // MARK: The login

    /// Unlike a dropped handle, this needs a new connection.
    @Test("a forgotten login is renewed")
    func forgottenLogin() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        try await file.expectContent(at: 0, count: 1_000)
        _ = try await server.send("reset")
        _ = try await server.send("logout")
        try await file.expectContent(at: 500, count: 2 << 20)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// Repeating it can lock the account.
    @Test("a refused login is tried once")
    func refusedLogin() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("deny")
        #expect(await code(try await server.client().open(known: "clip.mov")) == .authenticationFailed)
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1)
        #expect(counts["SESSION_SETUP"] == 2) // the challenge, then the answer
    }

    @Test("a share that cannot be opened costs one login", arguments: ["missing", "denied"])
    func unavailableShare(share: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        #expect(await code(try await server.client().open(known: "clip.mov", share: share)) == .shareUnavailable)
        #expect(try await server.counts()["SESSION_SETUP"] == 2)
    }

    /// SMB 2.1 has no encryption, and this 3.1.1 server names no cipher.
    @Test("required encryption is not dropped", arguments: [528, 785])
    func encryption(dialect: Int) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("dialect \(dialect)")
        let client = server.client { $0.encryption = .required }
        #expect(await code(try await client.open(known: "clip.mov")) == .encryptionUnavailable)
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1)
        #expect(counts["TREE_CONNECT"] == nil, "a share was opened in the clear")
    }

    // MARK: The connection

    @Test("a port nobody listens on is unreachable")
    func refusedConnection() async throws {
        let client = SMBClient(host: "127.0.0.1", port: 1, pool: SMBConnectionPool(log: .disabled))
        #expect(await code(try await client.open(known: "clip.mov")) == .unreachable)
    }

    @Test("a server that hangs up on every READ is given up after one retry")
    func alwaysLost() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "hangup.mov")
        #expect(await code(file) == .connectionLost)
        #expect(try await server.counts()["NEGOTIATE"] == 2)
        #expect(await code(file, 0..<4 << 20) == .connectionLost)
        #expect(try await server.counts()["NEGOTIATE"] == 4)
    }

    /// After a reset, writing to the socket raises SIGPIPE, which would end this
    /// process.
    @Test("a connection lost between reads is replaced", arguments: ["drop", "cut"])
    func lostBetweenReads(how: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        for round in 1...10 {
            try await file.expectContent(at: 0, count: 100)
            _ = try await server.send(how)
            try await file.expectContent(at: 500, count: 100)
            #expect(try await server.counts()["NEGOTIATE"] == round + 1)
        }
    }

    @Test("a large read survives the loss of its connection")
    func lostDuringARead() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        try await file.prepare()
        _ = try await server.send("rate 40")
        let reading = Task { try await file.expectContent(at: 9, count: 16 << 20) }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 6 }
        _ = try await server.send("drop")
        try await reading.value
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    /// The thread and the socket behind it must go with the read, and reading on
    /// must not add more.
    @Test("a server that stops answering leaves nothing behind")
    func silentServer() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client {
            $0.requestTimeout = .milliseconds(300)
            $0.connectTimeout = .milliseconds(300)
        }
        let file = try await client.open(known: "clip.mov")
        try await file.expectContent(at: 0, count: 1_000)
        _ = try await server.send("mute")
        #expect(await code(file, 0..<1 << 20) == .timedOut)
        try await waitUntil { client.pool.connections.isEmpty }
        _ = try await server.send("unmute")
        try await waitUntil { try await server.clientCount() == 0 }
        for index in 0..<50 { try await client.open(known: "\(index).mov").expectContent(at: 0, count: 1_000) }
        #expect(try await server.clientCount() == 1)
    }

    // MARK: Log

    @Test("reading is logged without saying where, what or who")
    func log() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let lines = Notes<String>()
        let log = SMBLog(minimumLevel: .debug) { _, line in lines.add(line) }
        let client = server.client(host: "localhost", log: log)
        let (healthy, bad) = try await (client.open(known: "clip.mov"), client.open(known: "bad.mov"))
        try await healthy.expectContent(at: 0, count: 100)
        for _ in 0..<30 { _ = await code(bad) }
        _ = await code(try await client.open(known: "missing.mov"))
        _ = await code(try await client.open(known: "clip.mov", share: "denied"))
        client.reconnect()
        try await waitUntil { lines.all.contains { $0.contains("[SMB-MEDIA] disconnected") } }
        // What was asked for is no loss.
        #expect(!lines.all.contains { $0.contains("connection lost") })
        try await healthy.expectContent(at: 0, count: 100)
        _ = try await server.send("drop")
        try await waitUntil { lines.all.contains { $0.contains("[SMB-MEDIA] connection lost") } }
        for text in ["[SMB-LANE] created", "[SMB-MEDIA] connected", "[SMB-MEDIA] read failed", "[SMB-MEDIA] connect failed"] {
            #expect(lines.all.contains { $0.contains(text) }, "\(text) is missing")
        }
        #expect(lines.all.count { $0.contains("read failed") } <= 20, "a failing file floods the log")
        for word in ["localhost", "127.0.0.1", "\(server.port)", "share", "clip", "bad.mov", "denied", "someone", "secret"] {
            #expect(!lines.all.contains { $0.contains(word) && !$0.contains("shareUnavailable") }, "\(word) is in the log")
        }
    }
}
