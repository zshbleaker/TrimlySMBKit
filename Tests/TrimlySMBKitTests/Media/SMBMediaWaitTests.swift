import Foundation
import Testing
@testable import TrimlySMBKit

/// The thread sleeps until something happens. Here every kind of thing that can
/// happen is the only one, so that nothing else can hide that it was missed.
@Suite("What ends the wait of a media connection", .timeLimit(.minutes(1)), .needsFakeServer)
struct SMBMediaWaitTests {
    private func since(_ start: ContinuousClock.Instant) -> Duration { .now - start }

    // MARK: Commands

    /// Looking for new requests every 20 ms would take 10 ms on average, and
    /// more half of the time.
    @Test("a read is sent at once while another file's READ hangs")
    func newRead() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (stuck, file) = try await (client.open(known: "stuck.mov"), client.open(known: "clip.mov"))
        try await file.prepare()
        let hanging = Ending.of { () throws(SMBError) in _ = try await stuck.read(0..<100) }
        try await waitUntil { try await server.counts()["READ"] == 1 }
        var delays: [Duration] = []
        for round in 0..<31 {
            let started = ContinuousClock.now
            _ = try await file.read(Int64(round)..<Int64(round) + 1_000)
            delays.append(since(started))
        }
        #expect(delays.sorted()[15] < .milliseconds(8), "the median of \(delays)")
        client.close()
        #expect(await hanging.value.error == SMBError(.closed))
    }

    /// Two shares and one connection. The first hangs in the handshake, so the
    /// second gets its turn only when nobody wants the first any more.
    @Test("losing the last interest in a connection hands it over at once", arguments: ["cancel", "file", "client"])
    func lostInterest(how: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("mute")
        let pool = SMBConnectionPool(maximumConnectionsPerServer: 1, log: .disabled)
        let (first, second) = (server.client(pool: pool), server.client(pool: pool))
        let (unwanted, wanted) = try await (first.open(known: "a.mov"), second.open(known: "b.mov"))
        let hanging = Ending.of { () throws(SMBError) in _ = try await unwanted.read(0..<100) }
        try await waitUntil { try await server.counts()["NEGOTIATE"] == 1 }
        let waiting = Task { try await wanted.expectContent(at: 0, count: 100) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await server.counts()["NEGOTIATE"] == 1)
        _ = try await server.send("unmute")

        let started = ContinuousClock.now
        switch how {
        case "cancel": hanging.cancel()
        case "file": unwanted.close()
        default: first.close()
        }
        try await waiting.value
        #expect(since(started) < .seconds(5), "waited for a timeout")
        #expect(await hanging.value.error?.code == (how == "cancel" ? .cancelled : .closed))
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    /// The name lookup never returns here, unless that is the news.
    @Test("every kind of news ends the wait for a lookup", arguments: ["cancel", "read", "close", "disconnect", "dialled"])
    func duringALookup(news: String) throws {
        let connection = try SMBMediaConnection()
        let driver = SMBMediaDriver(label: "test", idleTimeout: .seconds(45), log: .disabled) { _ in }
        let file = SMBMediaFile("share/a.mov", login: .test(host: "nas.invalid"))
        let read = try SMBRead(0..<100, of: file, priority: .playback)
        read.assign(to: connection.wakeup)
        driver.step([.read(read)])
        #expect(!connection.wakeup.wait(until: SMBClock.now), "nothing has happened yet")
        let started = SMBClock.now
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { connection.wake() } // or it never ends
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.05)
            switch news {
            case "cancel": read.cancel()
            case "read": connection.post(read)
            case "close": connection.post(.close(file: file.id))
            case "disconnect": connection.post(.disconnect(login: file.tree.login.id, whenIdle: false))
            default: connection.post(.dialled(0))
            }
            if news != "cancel" { connection.wake() }
        }
        driver.wait(or: connection.wakeup)
        #expect(SMBClock.now - started < 5)
    }

    /// Nothing can interrupt the lookup itself, which takes seconds. Without a
    /// network it may fail at once instead.
    @Test("closing a file or its client ends a read during the lookup", arguments: ["file", "client"])
    func closingDuringALookup(what: String) async throws {
        let client = SMBClient(host: "smbkit-test-no-such-host-\(what).local", pool: SMBConnectionPool(log: .disabled))
        let file = try await client.open(known: "clip.mov")
        let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<100) }
        try await Task.sleep(for: .milliseconds(300))
        let started = ContinuousClock.now
        if what == "file" { file.close() } else { client.close() }
        let ending = await reading.value
        #expect(ending.error?.code == .closed || ending.error?.code == .unreachable)
        #expect(ending.time - started < .seconds(1))
    }

    // MARK: Deadlines

    @Test("a handshake that hangs ends after two connect timeouts")
    func handshake() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("mute")
        let file = try await server.client { $0.connectTimeout = .milliseconds(300) }.open(known: "clip.mov")
        let started = ContinuousClock.now
        await #expect(throws: SMBError(.timedOut)) { try await file.read(0..<100) }
        #expect(since(started) >= .milliseconds(600) && since(started) < .seconds(5))
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    @Test("a file that never opens ends after the request timeout, and once more")
    func open() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client {
            $0.requestTimeout = .milliseconds(300)
            $0.connectTimeout = .milliseconds(400)
        }
        let first = try await client.open(known: "a.mov")
        try await first.expectContent(at: 0, count: 100)
        _ = try await server.send("reset")
        _ = try await server.send("mute")
        let second = try await client.open(known: "b.mov")
        let started = ContinuousClock.now
        await #expect(throws: SMBError(.timedOut)) { try await second.read(0..<100) }
        #expect(since(started) >= .milliseconds(700) && since(started) < .seconds(5))
        #expect(try await server.counts() == ["CREATE": 1, "NEGOTIATE": 1, "MESSAGES": 2])
    }

    @Test("a CLOSE that is never answered costs the connection")
    func close() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.requestTimeout = .milliseconds(300) }
        let file = try await client.open(known: "clip.mov")
        try await file.expectContent(at: 0, count: 100)
        _ = try await server.send("mute")
        let started = ContinuousClock.now
        file.close()
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(since(started) >= .milliseconds(300) && since(started) < .seconds(5))
        #expect(try await server.counts()["CLOSE"] == 1)
    }

    @Test("a READ that is never answered is given up after two request timeouts")
    func read() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client { $0.requestTimeout = .milliseconds(300) }.open(known: "stuck.mov")
        let started = ContinuousClock.now
        await #expect(throws: SMBError(.timedOut)) { try await file.read(0..<100) }
        #expect(since(started) >= .milliseconds(600) && since(started) < .seconds(5))
        #expect(try await server.counts()["NEGOTIATE"] == 2)
        #expect(try await server.counts()["READ"] == 2)
    }

    /// Reconnecting would cost all the others, so both attempts are waited out in
    /// one, without a second READ.
    @Test("a READ that others overtake gets twice the time and no retry")
    func overtakenRead() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.requestTimeout = .milliseconds(800) }
        let (stuck, file) = try await (client.open(known: "stuck.mov"), client.open(known: "clip.mov"))
        try await file.prepare()
        let started = ContinuousClock.now
        let hanging = Ending.of { () throws(SMBError) in _ = try await stuck.read(0..<100) }
        try await waitUntil { try await server.counts()["READ"] == 1 }
        while since(started) < .milliseconds(1_200) {
            try await file.expectContent(at: 5, count: 100)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await server.counts()["NEGOTIATE"] == 1)
        let ending = await hanging.value
        #expect(ending.error == SMBError(.timedOut))
        #expect(ending.time - started >= .milliseconds(1_600) && ending.time - started < .seconds(5))
        try await file.expectContent(at: 5, count: 100)
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    @Test("a read ends with its own timeout, whatever it waits for", arguments: ["connection", "answer"])
    func readTimeout(waitingFor what: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        if what == "connection" { _ = try await server.send("mute") }
        let file = try await server.client { $0.readTimeout = .milliseconds(300) }.open(known: "stuck.mov")
        let started = ContinuousClock.now
        await #expect(throws: SMBError(.timedOut)) { try await file.read(0..<100) }
        #expect(since(started) >= .milliseconds(300) && since(started) < .seconds(5))
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// 48 blocks at 2 MB/s take 6 s, three times what each may wait. A lost
    /// connection must not count against those that are still in line either.
    @Test("a read in line does not time out while others are answered", arguments: [false, true])
    func overload(losesConnection: Bool) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.readTimeout = .seconds(2) }
        try await client.open(known: "first.mov").prepare()
        _ = try await server.send("rate 2")
        let started = ContinuousClock.now
        let reads = (0..<48).map { index in
            Ending.of { () throws(SMBError) in
                _ = try await client.open(known: "\(index).mov").read(0..<256 << 10)
            }
        }
        if losesConnection {
            try await Task.sleep(for: .seconds(3))
            _ = try await server.send("drop")
        }
        for read in reads { #expect(await read.value.error == nil) }
        #expect(since(started) > .seconds(4), "the link was too fast to keep anybody waiting")
        #expect(try await server.counts()["NEGOTIATE"] == (losesConnection ? 2 : 1))
    }

    /// By then the reads have been in line for longer than they may wait on a
    /// silent server.
    @Test("a server that falls silent ends the reads in line after the read timeout")
    func silenceAfterOverload() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.readTimeout = .seconds(2) }
        try await client.open(known: "first.mov").prepare()
        _ = try await server.send("rate 2")
        let reads = (0..<48).map { index in
            Ending.of { () throws(SMBError) in
                _ = try await client.open(known: "\(index).mov").read(0..<256 << 10)
            }
        }
        try await Task.sleep(for: .seconds(3))
        let silent = ContinuousClock.now
        _ = try await server.send("mute")
        var ends: [Ending] = []
        for read in reads { ends.append(await read.value) }
        let failed = ends.filter { $0.error != nil }
        #expect(failed.count > 8 && failed.count < 48)
        for ending in failed {
            #expect(ending.error == SMBError(.timedOut))
            // The last answer may have come a little before the silence.
            #expect(ending.time - silent > .seconds(1.5) && ending.time - silent < .seconds(10))
        }
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// The first share's file stays open and quiet, so nothing but time ends its
    /// turn.
    @Test("a silent share gives its connection away after a moment")
    func turn() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(pool: SMBConnectionPool(maximumConnectionsPerServer: 1, log: .disabled))
        let first = try await client.open(known: "a.mov", share: "first")
        let second = try await client.open(known: "b.mov", share: "second")
        // Before the last read, after which the share is silent. A clock that is
        // started when that read has returned may start late.
        let started = ContinuousClock.now
        try await first.expectContent(at: 0, count: 100)
        try await second.expectContent(at: 0, count: 100)
        #expect(since(started) >= .milliseconds(250) && since(started) < .seconds(5))
        try await first.expectContent(at: 7, count: 100)
        #expect(try await server.counts()["NEGOTIATE"] == 3)
        #expect(try await server.clientCount() == 1)
    }

    /// A turn that nothing cuts short lasts 2 s here.
    @Test("a busy share gives way to a player soon, and to others at the limit", arguments: [
        (SMBPriority.playback, 0, 1.5), (.interactive, 1.5, 6),
    ])
    func busyTurn(priority: SMBPriority, earliest: Double, latest: Double) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("rate 40")
        let client = server.client(pool: SMBConnectionPool(maximumConnectionsPerServer: 1, log: .disabled))
        let first = try await client.open(known: "a.mov", share: "first")
        let second = try await client.open(known: "b.mov", share: "second")
        let copying = Task { for try await _ in first.chunks(priority: .background) {} }
        defer { copying.cancel() }
        try await waitUntil { try await server.counts()["READ"] ?? 0 > 4 }
        let started = ContinuousClock.now
        try await second.expectContent(at: 0, count: 100, priority: priority)
        #expect(since(started) >= .seconds(earliest) && since(started) < .seconds(latest))
    }

    @Test("a connection without an open file ends after the idle timeout, and its thread with it")
    func idle() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let pool = SMBConnectionPool(idleTimeout: .milliseconds(300), log: .disabled)
        let client = server.client(pool: pool)
        let file = try await client.open(known: "clip.mov")
        try await file.expectContent(at: 0, count: 100)
        let label = try #require(pool.connections.first).label
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await server.clientCount() == 1, "a file is open")
        let started = ContinuousClock.now
        file.close()
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(since(started) >= .milliseconds(290) && since(started) < .seconds(5))
        try await waitUntil { !mediaThreads().contains(label) }
        #expect(pool.connections.isEmpty)
        #expect(try await server.counts()["CLOSE"] == 1)
    }
}
