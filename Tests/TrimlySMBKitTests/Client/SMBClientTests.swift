import Foundation
import Testing
@testable import TrimlySMBKit

/// Ending a client's connections, and what a client does without a server.
@Suite("SMB client", .timeLimit(.minutes(2)))
struct SMBClientTests {
    @Test("a host that is none is refused by every request")
    func invalidHost() async {
        let client = SMBClient(host: "not a host")
        await #expect(throws: SMBError(.invalidHost)) { try await client.shares() }
        await #expect(throws: SMBError(.invalidHost)) { try await client.items(in: "share") }
        await #expect(throws: SMBError(.invalidHost)) { try await client.item(at: "share/clip.mov") }
        await #expect(throws: SMBError(.invalidHost)) { try await client.open("share/clip.mov") }
    }

    @Test("a port nobody listens on is unreachable, not a login problem")
    func refusedConnection() async {
        let client = SMBClient(host: "127.0.0.1", port: 1, pool: SMBConnectionPool(log: .disabled))
        let error = await #expect(throws: SMBError.self) { try await client.shares() }
        #expect(error?.code == .unreachable)
    }

    @Test("a closed client refuses everything")
    func closedClient() async {
        let client = SMBClient(host: "127.0.0.1", port: 1)
        #expect(!client.isClosed)
        client.close()
        client.close()
        #expect(client.isClosed)
        client.reconnect()
        client.closeIdleConnections()
        await #expect(throws: SMBError(.closed)) { try await client.shares() }
        await #expect(throws: SMBError(.closed)) { try await client.items(in: "share") }
        await #expect(throws: SMBError(.closed)) { try await client.open("share/clip.mov") }
    }

    /// Nothing can interrupt the lookup itself: a `.local` name nobody has takes
    /// seconds. Without a network it may fail at once instead.
    @Test("closing ends a request whose server is still being looked up")
    func closingDuringALookup() async throws {
        let client = SMBClient(host: "smbkit-test-no-such-host.local", pool: SMBConnectionPool(log: .disabled))
        let listing = Ending.of { () throws(SMBError) in _ = try await client.shares() }
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        client.close()
        let ending = await listing.value
        #expect(ending.error?.code == .closed || ending.error?.code == .unreachable)
        #expect(ending.time - started < .seconds(1))
    }

    @Test("a lookup that takes too long ends with the connect timeout")
    func lookupTimeout() async {
        var configuration = SMBConfiguration()
        configuration.connectTimeout = .milliseconds(300)
        let client = SMBClient(
            host: "smbkit-test-no-such-host-either.local", configuration: configuration,
            pool: SMBConnectionPool(log: .disabled)
        )
        let started = ContinuousClock.now
        let ending = await Ending.of { () throws(SMBError) in _ = try await client.shares() }.value
        #expect(ending.error?.code == .timedOut || ending.error?.code == .unreachable)
        #expect(ending.time - started < .seconds(2))
    }

    /// The request would otherwise go on for 20 s. A periodic look every 20 ms
    /// would take 10 ms on average, and half of the time more.
    @Test("closing ends a hung listing at once", .needsFakeServer)
    func closingDuringAListing() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        var delays: [Duration] = []
        for round in 1...15 {
            let client = server.client()
            let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "share/stuck") }
            try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == round }
            let started = ContinuousClock.now
            client.close()
            let ending = await listing.value
            #expect(ending.error == SMBError(.closed))
            delays.append(ending.time - started)
        }
        #expect(delays.sorted()[7] < .milliseconds(10), "the median of \(delays)")
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(try await server.counts()["NEGOTIATE"] == 15, "a closed client connected again")
    }

    @Test("cancelling a listing on its way keeps its connection", .needsFakeServer)
    func cancelling() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("reset")
        _ = try await server.send("hold")
        let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "share/folder") }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 1 }
        listing.cancel()
        #expect(await listing.value.error == SMBError(.cancelled))
        _ = try await server.send("release")
        #expect(try await client.items(in: "share/folder").count == 9)
        #expect(try await server.counts()["NEGOTIATE"] == nil)
    }

    @Test("reconnecting cuts off a hung listing, which is tried once more", .needsFakeServer)
    func reconnecting() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "other/empty")
        let listing = Ending.of { () throws(SMBError) in _ = try await client.items(in: "share/stuck") }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 3 }
        client.reconnect()
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 4 }
        #expect(try await server.clientCount() == 1, "the idle connection should be gone as well")
        client.reconnect()
        #expect(await listing.value.error == SMBError(.connectionLost))
        #expect(try await client.items(in: "share/empty").isEmpty)
    }

    /// Only a closed client may end the listing, and then it says so.
    @Test("a listing in progress survives everything but close", .needsFakeServer, arguments: ["idle", "reconnect", "close"])
    func listingInProgress(ending: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share/empty")
        _ = try await server.send("hold")
        _ = try await server.send("reset")
        let listing = Task { try await client.items(in: "share/folder").count }
        try await waitUntil { try await server.counts()["QUERY_DIRECTORY"] == 1 }
        switch ending {
        case "idle": client.closeIdleConnections()
        case "reconnect": client.reconnect()
        default: client.close()
        }
        _ = try await server.send("release")
        if ending == "close" {
            await #expect(throws: SMBError(.closed)) { try await listing.value }
        } else {
            #expect(try await listing.value == 9)
        }
        #expect(try await server.counts()["NEGOTIATE"] == (ending == "reconnect" ? 1 : nil))
        try await waitUntil { try await server.clientCount() == (ending == "reconnect" ? 1 : 0) }
    }

    @Test("idle connections are closed and reopened when needed", .needsFakeServer)
    func idleConnections() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        _ = try await client.items(in: "share")
        _ = try await client.items(in: "other")
        #expect(try await server.clientCount() == 2)
        client.closeIdleConnections()
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(try await client.items(in: "share").count == 4)
    }

    /// Each would leave three behind: the socket and both ends of the wakeup.
    @Test("releasing a client closes its connections and descriptors", .needsFakeServer)
    func releasing() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let before = openDescriptorCount()
        for _ in 0..<200 { #expect(try await server.client().items(in: "share/empty").isEmpty) }
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(openDescriptorCount() < before + 300)
    }
}
