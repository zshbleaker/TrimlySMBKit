import Foundation
import Testing
@testable import TrimlySMBKit

/// What metadata costs the server, and what becomes of connections that are
/// refused, lost or silent.
@Suite("Connections for metadata", .timeLimit(.minutes(2)), .needsFakeServer)
struct SMBMetadataConnectionTests {
    // MARK: Cost

    @Test("all requests to a share use one connection, and a query is one round trip")
    func cost() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        #expect(try await server.clientCount() == 0, "making a client must not connect")
        try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<8 {
                group.addTask { try await client.items(in: index.isMultiple(of: 2) ? "share/folder" : "share/large").count }
            }
            for try await count in group { #expect(count == 9 || count == 2_000) }
        }
        #expect(try await server.counts()["NEGOTIATE"] == 1)
        #expect(try await server.clientCount() == 1)

        _ = try await server.send("reset")
        _ = try await client.items(in: "share/folder")
        // The entries, then "no more".
        #expect(try await server.counts() == ["CREATE": 1, "QUERY_DIRECTORY": 2, "CLOSE": 1, "MESSAGES": 4])

        _ = try await server.send("reset")
        _ = try await client.item(at: "share/clip.mov")
        #expect(try await server.counts() == ["CREATE": 1, "QUERY_INFO": 2, "CLOSE": 1, "MESSAGES": 1])

        _ = try await client.items(in: "other/folder")
        _ = try await client.items(in: "share/folder")
        #expect(try await server.counts()["NEGOTIATE"] == 1)
        #expect(try await server.clientCount() == 2)
    }

    /// "localhost" lists [::1] first, where the server's port never answers.
    @Test("a dead first address does not hide the second")
    func deadFirstAddress() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let started = ContinuousClock.now
        #expect(try await server.client(host: "localhost").item(at: "share/clip.mov").kind == .file)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    // MARK: Refusals

    /// Every refused login brings the account closer to being locked.
    @Test("a refused login is tried once")
    func refusedLogin() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("deny")
        let client = server.client()
        let refused = SMBError(.authenticationFailed, status: 0xC000_006D, posixCode: ECONNREFUSED)
        await #expect(throws: refused) { try await client.items(in: "share") }
        #expect(try await server.counts()["SESSION_SETUP"] == 2) // the challenge, then the answer
        _ = try await server.send("reset")
        await #expect(throws: refused) { try await client.shares() }
        #expect(try await server.counts()["SESSION_SETUP"] == 2)
    }

    @Test("a share that cannot be opened costs one login", arguments: ["denied", "missing"])
    func unavailableShare(share: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let error = await #expect(throws: SMBError.self) { try await client.items(in: SMBPath(share: share)) }
        #expect(error?.code == .shareUnavailable)
        #expect(try await server.counts()["SESSION_SETUP"] == 2)
    }

    /// The server speaks SMB 2.1, which has no encryption.
    @Test("required encryption is not dropped")
    func encryption() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.encryption = .required }
        let refused = { (error: any Error) in (error as? SMBError)?.code == .encryptionUnavailable }
        await #expect(performing: { try await client.items(in: "share") }, throws: refused)
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1)
        #expect(counts["SESSION_SETUP"] ?? 0 <= 1, "the answer to the login challenge was sent")
        await #expect(performing: { try await client.item(at: "share/clip.mov") }, throws: refused)
        await #expect(performing: { try await client.shares() }, throws: refused)
        #expect(try await server.counts()["TREE_CONNECT"] == nil, "a share was opened in the clear")
    }

    /// A 3.1.1 server that names no cipher takes the login and hangs up on the
    /// first encrypted request. That is an answer: another login gets no other.
    @Test("a server without a cipher is explained at one login")
    func noCipher() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("dialect 785")
        let client = server.client { $0.encryption = .required }
        let error = await #expect(throws: SMBError.self) { try await client.items(in: "share") }
        #expect(error?.code == .encryptionUnavailable)
        #expect(try await server.counts()["SESSION_SETUP"] == 2)

        _ = try await server.send("reset")
        _ = try await server.send("deny")
        let refused = await #expect(throws: SMBError.self) { try await client.items(in: "share") }
        #expect(refused?.code == .authenticationFailed)
        #expect(try await server.counts()["SESSION_SETUP"] == 2)
    }

    // MARK: Lost connections

    /// Nobody watches an idle connection, so the next request is written to a
    /// closed socket. After a reset that raises SIGPIPE, which would end this
    /// process.
    @Test("a connection lost between requests is replaced", arguments: ["drop", "cut"])
    func lostBetweenRequests(how: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share/folder")
        _ = try await server.send(how)
        try await waitUntil { try await server.clientCount() == 0 }
        _ = try await server.send("reset")
        #expect(try await client.items(in: "share/folder").count == 9)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    @Test("a connection lost during a request is replaced")
    func lostDuringARequest() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("mute")
        let listing = Task { try await client.items(in: "share/folder") }
        try await waitUntil { try await server.counts()["CREATE"] == 1 }
        _ = try await server.send("unmute")
        _ = try await server.send("drop")
        #expect(try await listing.value.count == 9)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// The socket is fine, but every request on it would fail from now on.
    @Test("a forgotten login is renewed")
    func forgottenLogin() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("logout")
        #expect(try await client.item(at: "share/root.mov").size == 4_096)
        _ = try await server.send("logout")
        #expect(try await client.items(in: "share/folder").count == 9)
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    @Test("a folder that always costs the connection is given up after one retry")
    func alwaysLost() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let error = await #expect(throws: SMBError.self) { try await client.items(in: "share/hangup") }
        #expect(error?.code == .connectionLost)
        #expect(try await server.counts()["NEGOTIATE"] == 2)
        #expect(try await client.items(in: "share/empty").isEmpty)
    }

    // MARK: Idle connections

    @Test("connections for metadata end after the idle timeout, and the next request makes a new one")
    func idle() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .milliseconds(500), log: .disabled))
        let file = try await client.open("share/clip.mov")
        _ = try await client.shares()
        for share in ["one", "two", "share"] { _ = try await client.items(in: SMBPath(share: share)) }
        let used = ContinuousClock.now
        try await waitUntil { try await server.clientCount() == 1 }
        #expect(ContinuousClock.now - used > .milliseconds(400) && ContinuousClock.now - used < .seconds(10))
        _ = try await server.send("reset")
        try await file.expectContent(at: 0, count: 100)
        #expect(try await server.counts()["NEGOTIATE"] == nil, "the file's connection was closed")
        #expect(try await client.items(in: "share/folder").count == 9)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
        try await waitUntil { try await server.clientCount() == 1 }
    }

    @Test("a share that is in use does not keep the connections of others")
    func idleBesideABusyOne() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .seconds(1.5), log: .disabled))
        _ = try await client.items(in: "share/empty")
        _ = try await client.items(in: "other/empty")
        try await waitUntil {
            _ = try await client.items(in: "share/empty")
            return try await server.clientCount() == 1
        }
        _ = try await client.items(in: "share/empty")
        #expect(try await server.counts()["NEGOTIATE"] == 2, "the connection in use was closed")
    }

    /// Requests run one at a time, so the one for `waiting` cannot start. Its
    /// connection must be there when it can.
    @Test("a share that keeps the line waiting keeps only the connections that are waited for")
    func idleBehindAListing() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .seconds(1), log: .disabled))
        for share in ["idle", "waiting"] { _ = try await client.item(at: SMBPath(share: share, components: ["root.mov"])) }
        _ = try await server.send("hold")
        let listing = Task { try await client.items(in: "busy/empty") }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 1 }
        let query = Task { try await client.item(at: "waiting/root.mov", priority: .playback) }
        try await waitUntil { client.metadata.waitingCount == 1 }
        #expect(try await server.clientCount() == 3)
        try await waitUntil { try await server.clientCount() == 2 }
        #expect(client.metadata.waitingCount == 1, "the listing was over")
        // The other one has been idle for as long by now.
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await server.clientCount() == 2)
        _ = try await server.send("release")
        #expect(try await listing.value.isEmpty)
        #expect(try await query.value.size == 4_096)
        #expect(try await server.counts()["NEGOTIATE"] == 3, "a connection in use was closed")
    }

    @Test("a connection is no longer waited for when the request is cancelled")
    func idleAfterACancelledWait() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .milliseconds(500), log: .disabled))
        _ = try await client.item(at: "waiting/root.mov")
        let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "busy/stuck") }
        let query = Ending.of { () throws(SMBError) in _ = try await client.item(at: "waiting/root.mov") }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 1 && client.metadata.waitingCount == 1 }
        try await Task.sleep(for: .milliseconds(700))
        #expect(try await server.clientCount() == 2)
        query.cancel()
        // The listing alone would end the wait after 20 s.
        let cancelled = ContinuousClock.now
        try await waitUntil { try await server.clientCount() == 1 }
        #expect(ContinuousClock.now - cancelled < .seconds(10))
        client.close()
        #expect(await listing.value.error == SMBError(.closed))
    }

    @Test("idle connections end while another share is being connected")
    func idleDuringAConnect() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .milliseconds(500), log: .disabled))
        _ = try await client.items(in: "idle/empty")
        _ = try await server.send("mute")
        let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "busy/empty") }
        try await waitUntil { try await server.counts()["NEGOTIATE"] == 2 }
        let started = ContinuousClock.now
        try await waitUntil { try await server.clientCount() == 1 }
        #expect(ContinuousClock.now - started < .seconds(10), "waited for the connect to end")
        client.close()
        #expect(await listing.value.error == SMBError(.closed))
    }

    @Test("idle connections end although the line is never empty")
    func idleBesideAFullLine() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .milliseconds(500), log: .disabled))
        _ = try await client.items(in: "idle/empty")
        // A round trip each, so that the next ones are in line in time.
        _ = try await server.send("rtt 20")
        let querying = (0..<8).map { _ in
            Task { while !Task.isCancelled { _ = try await client.item(at: "busy/root.mov") } }
        }
        defer { for task in querying { task.cancel() } }
        try await waitUntil { try await server.clientCount() == 2 }
        let started = ContinuousClock.now
        try await waitUntil { try await server.clientCount() == 1 }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    /// The idle time begins when a request ends.
    @Test("a listing that outlasts the idle timeout keeps its connection for the next in line")
    func notIdle() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .milliseconds(300), log: .disabled))
        _ = try await server.send("rtt 200")
        let listing = Task { try await client.items(in: "share/large") }
        try await waitUntil { try await server.counts()["CREATE"] == 1 }
        let waiting = Task { try await client.items(in: "share/empty") }
        try await waitUntil { client.metadata.waitingCount == 1 }
        #expect(try await listing.value.count == 2_000)
        #expect(try await waiting.value.isEmpty)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    @Test("waiting for the idle timeout does not keep a client")
    func released() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        weak var metadata: SMBMetadata?
        do {
            let client = server.client()
            _ = try await client.items(in: "share/empty")
            metadata = client.metadata
        }
        let started = ContinuousClock.now
        try await waitUntil { metadata == nil }
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(ContinuousClock.now - started < .seconds(20), "waited for the 45 s")
    }

    // MARK: Silence

    @Test("a folder that never answers times out twice and leaves nothing behind")
    func hungFolder() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let clients = (0..<8).map { _ in server.client { $0.requestTimeout = .seconds(1) } }
        for client in clients { _ = try await client.items(in: "share/empty") }
        _ = try await server.send("reset")
        let started = ContinuousClock.now
        let listings = clients.map { client in
            Ending.of { () throws(SMBError) in _ = try await client.items(in: "share/stuck") }
        }
        for listing in listings {
            let ending = await listing.value
            #expect(ending.error == SMBError(.timedOut))
            #expect(ending.time - started > .seconds(1.9) && ending.time - started < .seconds(15))
        }
        #expect(try await server.counts()["NEGOTIATE"] == 8)
        for client in clients { #expect(try await client.items(in: "share/empty").isEmpty) }
        try await waitUntil { try await server.clientCount() == 8 }
    }

    /// Every reply comes in time, all of them together do not. Nor would the one
    /// that waits behind them.
    @Test("a listing of many round trips may take longer than one request")
    func longListing() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client {
            $0.connectTimeout = .seconds(1)
            $0.requestTimeout = .seconds(1.5)
        }
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("rtt 500")
        let started = ContinuousClock.now
        let listing = Task { try await client.items(in: "share/large") }
        try await waitUntil { try await server.counts()["CREATE"] == 1 }
        let waiting = Task { try await client.item(at: "share/root.mov") }
        #expect(try await listing.value.count == 2_000)
        #expect(ContinuousClock.now - started > .seconds(3), "the folder was too quick to show anything")
        #expect(try await waiting.value.size == 4_096)
        #expect(try await server.counts()["NEGOTIATE"] == nil)
    }

    /// 64 KiB at 50 KB/s.
    @Test("one long reply may take longer than a request, too")
    func slowReply() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.requestTimeout = .seconds(1) }
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("rate 0.05")
        #expect(try await client.items(in: "share/large").count == 2_000)
        #expect(try await server.counts()["NEGOTIATE"] == nil)
    }

    @Test("a listing that stops halfway times out")
    func silentHalfway() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client {
            $0.connectTimeout = .seconds(1)
            $0.requestTimeout = .seconds(1)
        }
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("rtt 200")
        let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "share/large") }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 3 }
        let silent = ContinuousClock.now
        _ = try await server.send("mute")
        let ending = await listing.value
        #expect(ending.error == SMBError(.timedOut))
        // The request, then the connect of the second attempt.
        #expect(ending.time - silent > .seconds(1.8) && ending.time - silent < .seconds(10))
    }

    /// The next request must not wait for a folder that nobody wants any more.
    @Test("a cancelled listing gets no more time than any request")
    func cancelledListing() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.requestTimeout = .seconds(1) }
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("rtt 400")
        let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "share/large") }
        try await waitUntil { try await server.counts()["CREATE"] == 1 }
        listing.cancel()
        #expect(await listing.value.error == SMBError(.cancelled))
        #expect(try await client.items(in: "share/empty").isEmpty)
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1, "the listing was finished")
        #expect(counts["CREATE"] == 2)
    }

    /// The next in line has waited long enough, and has a time of its own.
    @Test("a connect that timed out is not repeated")
    func silentServer() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("mute")
        let client = server.client { $0.connectTimeout = .milliseconds(300) }
        let started = ContinuousClock.now
        await #expect(throws: SMBError(.timedOut)) { try await client.items(in: "share") }
        #expect(ContinuousClock.now - started >= .milliseconds(300))
        #expect(try await server.counts()["NEGOTIATE"] == 1)
        _ = try await server.send("unmute")
        #expect(try await client.items(in: "share").count == 4)
    }

    @Test("timeouts may be as long as a duration can be")
    func endlessTimeouts() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(idleTimeout: .seconds(Int64.max), log: .disabled)) {
            $0.connectTimeout = .seconds(Int64.max)
            $0.requestTimeout = .seconds(Int64.max)
        }
        #expect(try await client.items(in: "share").count == 4)
    }

    @Test("playback overtakes a waiting listing that would hang")
    func priority() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("hold")
        let first = Task { try await client.items(in: "share/folder") }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 1 }
        let stuck = Task { try await client.items(in: "share/stuck", priority: .background) }
        try await waitUntil { client.metadata.waitingCount == 1 }
        let playing = Task { try await client.item(at: "share/clip.mov", priority: .playback) }
        try await waitUntil { client.metadata.waitingCount == 2 }
        _ = try await server.send("release")
        #expect(try await playing.value.kind == .file)
        #expect(try await first.value.count == 9)
        client.close()
        await #expect(throws: SMBError(.closed)) { try await stuck.value }
    }

    // MARK: Log

    @Test("failures are logged without saying where or who")
    func log() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let lines = Notes<String>()
        let client = server.client(host: "localhost", log: SMBLog(minimumLevel: .debug) { _, line in lines.add(line) }) {
            $0.requestTimeout = .milliseconds(200)
        }
        _ = try? await client.items(in: "share/stuck")
        _ = try? await client.items(in: "denied")
        let failures = lines.all.filter { $0.contains("[SMB-METADATA]") && $0.contains(" failed ") }
        #expect(failures.count == 3)
        #expect(failures.first?.contains("request failed conn=") == true)
        #expect(failures.last?.contains("connect failed conn=") == true)
        for word in ["localhost", "127.0.0.1", "\(server.port)", "share/", "stuck", "denied", "someone", "secret"] {
            #expect(!lines.all.contains { $0.contains(word) }, "\(word) is in the log")
        }
    }
}
