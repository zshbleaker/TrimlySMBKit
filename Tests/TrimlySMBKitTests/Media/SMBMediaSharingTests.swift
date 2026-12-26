import Foundation
import Testing
@testable import TrimlySMBKit

/// What reading costs the server, and who shares what.
@Suite("Connections for files", .timeLimit(.minutes(2)), .needsFakeServer)
struct SMBMediaSharingTests {
    // MARK: One connection

    @Test("all reads of a file use one handle on one connection")
    func oneHandle() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        #expect(try await server.clientCount() == 0, "opening a known file must not connect")
        for index in 0..<8 { try await file.expectContent(at: Int64(index * 5_000_011), count: 65_536) }
        try await file.expectContent(at: 100 << 20 + 7, count: 4 << 20)
        #expect(try await server.send("share") == "7", "others may no longer rename or delete the file")
        file.close()
        try await waitUntil { try await server.counts()["CLOSE"] == 1 }
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1)
        #expect(counts["CREATE"] == 1)
        #expect(counts["READ"] == 8 + 16)
        #expect(counts["QUERY_INFO"] == nil)
    }

    @Test("files share a connection and keep their own handles")
    func manyFiles() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client(host: "localhost")
        var files: [SMBFile] = []
        for number in 0..<6 { files.append(try await client.open(known: "\(number).mov")) }
        for (index, file) in files.enumerated() { try await file.expectContent(at: Int64(index * 413), count: 4_096) }
        files[0].close()
        try await waitUntil { try await server.counts()["CLOSE"] == 1 }
        try await files[1].expectContent(at: 460, count: 4_096)
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1)
        #expect(counts["CREATE"] == 6)
        files.removeAll()
        try await waitUntil { try await server.counts()["CLOSE"] == 6 }
    }

    @Test("the next file reuses the connection, but not the handle")
    func reuse() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        for (round, name) in ["a.mov", "a.mov", "b.mov"].enumerated() {
            let file = try await client.open(known: name)
            try await file.expectContent(at: 11, count: 1_000)
            file.close()
            try await waitUntil { try await server.counts()["CLOSE"] == round + 1 }
        }
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == 1)
        #expect(counts["CREATE"] == 3)
    }

    /// Leaving a folder closes many files at once. One round trip each would be
    /// 2 s, before the next file could open.
    @Test("an open does not wait for earlier closes")
    func manyCloses() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        var files: [SMBFile] = []
        for index in 0..<40 {
            files.append(try await client.open(known: "\(index).mov"))
            try await files[index].expectContent(at: 0, count: 100)
        }
        let next = try await client.open(known: "next.mov")
        _ = try await server.send("rtt 50")
        let started = ContinuousClock.now
        files.removeAll()
        try await next.expectContent(at: 0, count: 100)
        #expect(ContinuousClock.now - started < .seconds(1))
        try await waitUntil { try await server.counts()["CLOSE"] == 40 }
    }

    @Test("a dead first address does not hide the second")
    func deadFirstAddress() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let started = ContinuousClock.now
        try await server.client(host: "localhost").open(known: "clip.mov").expectContent(at: 0, count: 100)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    // MARK: Several

    /// The first four keep their connections, and nobody reads with the login of
    /// somebody else.
    @Test("five clients of one pool use four connections and five logins")
    func fiveClients() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let pool = SMBConnectionPool(log: .disabled)
        var files: [SMBFile] = []
        for _ in 0..<5 {
            files.append(try await server.client(pool: pool).open(known: "clip.mov"))
            try await files[files.count - 1].expectContent(at: 91, count: 4_096)
        }
        #expect(try await server.clientCount() == 4)
        #expect(try await server.counts()["NEGOTIATE"] == 5)
        for file in files { try await file.expectContent(at: 107, count: 4_096) }
        #expect(try await server.clientCount() == 4)
    }

    @Test("two pools do not share a limit")
    func twoPools() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let pools = (0..<2).map { _ in SMBConnectionPool(maximumConnectionsPerServer: 2, log: .disabled) }
        var files: [SMBFile] = []
        for pool in pools {
            for share in 0..<3 {
                files.append(try await server.client(pool: pool).open(known: "clip.mov", share: "share\(share)"))
            }
        }
        for file in files { try await file.expectContent(at: 3, count: 100) }
        #expect(pools.map(\.connections.count) == [2, 2])
        #expect(try await server.clientCount() == 4)
    }

    /// Reads one after another leave gaps. Handing the connection over in each
    /// cost three shares on two connections 81 logins for 120 reads.
    @Test("sequential reads on three shares connect once each")
    func threeShares() async throws {
        let (clients, counts) = try await readSequentially(shares: 3)
        #expect(clients == 3)
        #expect(counts["NEGOTIATE"] == 3)
        #expect(counts["CREATE"] == 3)
    }

    @Test("more shares than connections all finish, within the limit")
    func sixShares() async throws {
        let (clients, counts) = try await readSequentially(shares: 6)
        #expect(clients <= 4)
        // Handovers are limited by time, not by the number of reads.
        #expect((6...18).contains(counts["NEGOTIATE"] ?? 0))
    }

    /// Twenty reads in a row on every share at once. Returns the most sockets the
    /// server saw, and its counts.
    private func readSequentially(shares: Int) async throws -> (clients: Int, counts: [String: Int]) {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        var clients = 0
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<shares {
                group.addTask {
                    let file = try await client.open(known: "clip.mov", share: "share\(index)")
                    for block in 0..<20 { try await file.expectContent(at: Int64(block) << 20 + Int64(index), count: 65_536) }
                }
            }
            for _ in 0..<shares {
                clients = max(clients, try await server.clientCount())
                try await group.next()
            }
        }
        return (max(clients, try await server.clientCount()), try await server.counts())
    }

    // MARK: The window

    /// The OPEN is the first to tell the round trip, and here it took a second.
    /// Each range starts on an empty link and tells it again.
    @Test("a file that opened late is read with the same window as any other", arguments: ["clip.mov", "late.mov"])
    func windowAfterALateOpen(name: String) async throws {
        let server = try await FakeServer.start(arguments: ["--rtt", "4"])
        defer { server.stop() }
        let file = try await server.client().open(known: name)
        try await file.prepare()
        _ = try await server.send("rate 5")
        // A small read on the idle link measures latency without including
        // the time to transfer a whole block. The large read measures throughput.
        for index in 0..<8 {
            let offset = Int64(index << 20)
            try await file.expectContent(at: offset, count: 4096)
            try await file.expectContent(at: offset + 4096, count: 1 << 20)
        }
        #expect(file.readWindow == 512 << 10)
    }

    // MARK: Priorities

    /// Strictly by priority, a thumbnail waited 3 s for every round of its reads.
    /// Measured in the player's blocks, not in seconds.
    @Test("a player that is short of data leaves a quarter of the link to others")
    func quarter() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (playing, browsing) = try await (client.open(known: "clip.mov"), client.open(known: "other.mov"))
        try await browsing.prepare()
        _ = try await server.send("rtt 10")
        _ = try await server.send("rate 8")
        // Always has another block waiting.
        let player = Ending.of { () throws(SMBError) in _ = try await playing.read(0..<256 << 20, priority: .playback) }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 8 }
        let before = try await server.counts()["READ"] ?? 0
        // Head, tail and two frames, each waiting for the one before.
        let reads = [(0, 1), (900, 2), (300, 4), (500, 4)]
        for (megabyte, blocks) in reads {
            try await browsing.expectContent(at: Int64(megabyte << 20), count: blocks * 256 << 10)
        }
        let blocks = reads.reduce(0) { $0 + $1.1 }
        let played = (try await server.counts()["READ"] ?? 0) - before - blocks
        #expect(played < 8 * blocks, "the reader waited for \(played) blocks of playback")
        #expect(played > blocks, "the player lost most of the link")
        player.cancel()
        _ = await player.value
    }

    /// The strip of the open file, and pictures of many others beside it. As many
    /// blocks of theirs as go before it is what it waits for.
    @Test("an interactive reader is not held up by many batch readers")
    func batch() async throws {
        /// Blocks the others get while one reader gets 24.
        func others(_ priority: SMBPriority) async throws -> Int {
            let server = try await FakeServer.start()
            defer { server.stop() }
            let client = server.client()
            let strip = try await client.open(known: "clip.mov")
            try await strip.prepare()
            _ = try await server.send("rtt 4")
            _ = try await server.send("rate 12")
            // Each always has another block waiting.
            let readers = (0..<6).map { index in
                Ending.of { () throws(SMBError) in
                    _ = try await client.open(known: "\(index).mov").read(0..<256 << 20, priority: priority)
                }
            }
            try await waitUntil { try await server.counts()["READ"] ?? 0 >= 12 }
            let before = try await server.counts()["READ"] ?? 0
            for frame in 0..<6 { try await strip.expectContent(at: Int64(frame * 50) << 20, count: 1 << 20) }
            let blocks = (try await server.counts()["READ"] ?? 0) - before - 24
            for reader in readers { reader.cancel() }
            for reader in readers { _ = await reader.value }
            return blocks
        }
        let (equal, batch) = try await (others(.interactive), others(.batch))
        #expect(batch * 2 < equal, "\(batch) blocks went before the strip, against \(equal)")
        #expect(batch > 0, "the others got nothing")
    }

    @Test("without a player, nothing is held back")
    func noPlayer() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (first, second) = try await (client.open(known: "a.mov"), client.open(known: "b.mov"))
        try await first.expectContent(at: 0, count: 100)
        _ = try await server.send("rate 20")
        let started = ContinuousClock.now
        async let one: Void = first.expectContent(at: 0, count: 4 << 20)
        async let other: Void = second.expectContent(at: 0, count: 4 << 20)
        _ = try await (one, other)
        // 8 MiB at 20 MB/s are 0.42 s.
        #expect(ContinuousClock.now - started < .seconds(1.5))
    }

    /// A long read does not go first for having come first.
    @Test("a small read does not wait for a large one")
    func smallBesideLarge() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let (large, small) = try await (client.open(known: "a.mov"), client.open(known: "b.mov"))
        try await small.prepare()
        _ = try await server.send("rate 20")
        let reading = Task { try await large.expectContent(at: 0, count: 32 << 20) } // 1.7 s
        defer { reading.cancel() }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 4 }
        let started = ContinuousClock.now
        try await small.expectContent(at: 0, count: 16 << 10)
        #expect(ContinuousClock.now - started < .milliseconds(500))
        try await reading.value
    }

    /// Cut to the room each of them leaves, a long read would end up in ever
    /// smaller pieces, and at half its speed.
    @Test("small reads do not cut a large one into pieces")
    func noFragments() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("rtt 2")
        let client = server.client()
        let (large, small) = try await (client.open(known: "a.mov"), client.open(known: "b.mov"))
        // Long enough for small reads beside it under a sanitizer, too.
        let reading = Task {
            try await large.expectContent(at: 0, count: 192 << 20)
        }
        var smallReads = 0
        while try await server.counts()["READ"] ?? 0 < 700 {
            try await small.expectContent(at: Int64(smallReads) * 1_000_003, count: 16 << 10)
            smallReads += 1
        }
        #expect(smallReads > 5)
        try await reading.value
        #expect(try await server.counts()["READ"] == 768 + smallReads)
    }

    // MARK: The end

    @Test("a pool that nobody uses any more ends its connections and threads at once")
    func releasingAPool() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        weak var pool: SMBConnectionPool?
        var label = ""
        do {
            let file = try await server.client().open(known: "clip.mov")
            try await file.expectContent(at: 0, count: 100)
            pool = file.client.pool
            label = try #require(pool?.connections.first).label
            #expect(mediaThreads().contains(label))
        }
        #expect(pool == nil)
        let started = ContinuousClock.now
        try await waitUntil { !mediaThreads().contains(label) }
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    /// Nothing ends the lookup, which takes seconds, but the thread need not wait
    /// for it. Without a network it may fail at once instead.
    @Test("a pool that is released during a lookup does not wait for it")
    func releasingAPoolDuringALookup() async throws {
        var label = ""
        do {
            let client = SMBClient(host: "smbkit-test-no-such-host-pool.local", pool: SMBConnectionPool(log: .disabled))
            let file = try await client.open(known: "clip.mov")
            let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<100) }
            try await waitUntil {
                label = client.pool.connections.first?.label ?? ""
                return mediaThreads().contains(label)
            }
            reading.cancel()
            _ = await reading.value
        }
        let started = ContinuousClock.now
        try await waitUntil { !mediaThreads().contains(label) }
        #expect(ContinuousClock.now - started < .seconds(1))
    }

    /// Each round would leave a thread, a socket and two ends of a wakeup.
    @Test("many clients and files leave no threads and no descriptors behind")
    func leaks() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let (threads, descriptors) = (mediaThreads().count, openDescriptorCount())
        let pool = SMBConnectionPool(log: .disabled)
        for round in 0..<200 {
            let client = server.client(pool: pool)
            for name in ["a.mov", "b.mov"] {
                try await client.open(known: name).expectContent(at: Int64(round), count: 100)
            }
        }
        try await waitUntil { try await server.clientCount() == 0 }
        try await waitUntil { pool.connections.isEmpty }
        #expect(mediaThreads().count < threads + 100)
        #expect(openDescriptorCount() < descriptors + 300)
    }
}
