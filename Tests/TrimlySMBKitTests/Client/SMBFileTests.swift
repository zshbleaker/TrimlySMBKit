import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("SMB file", .timeLimit(.minutes(2)))
struct SMBFileTests {
    /// Nobody listens there, so whatever asks the server fails.
    private func offline(configure: (inout SMBConfiguration) -> Void = { _ in }) -> SMBClient {
        var configuration = SMBConfiguration()
        configuration.opensFilesEagerly = false
        configure(&configuration)
        return SMBClient(
            host: "127.0.0.1", port: 1, configuration: configuration, pool: SMBConnectionPool(log: .disabled)
        )
    }

    // MARK: Opening

    @Test("opening a known file does not connect, unless that is wanted")
    func openingOffline() async throws {
        let item = SMBItem(path: "share/clip.mov", kind: .file, size: 10, modificationDate: .distantPast)
        let file = try await offline().open(item)
        #expect(file.item == item)
        #expect(file.size == 10)
        #expect(file.path == "share/clip.mov")
        let error = await #expect(throws: SMBError.self) {
            try await offline { $0.opensFilesEagerly = true }.open(known: "clip.mov")
        }
        #expect(error?.code == .unreachable)
    }

    @Test("only a file can be opened")
    func otherKinds() async {
        let client = offline()
        await #expect(throws: SMBError(.notAFile)) { try await client.open(SMBItem(path: "share/folder", kind: .directory)) }
        await #expect(throws: SMBError(.notAFile)) { try await client.open(SMBItem(path: "share", kind: .file)) }
        await #expect(throws: SMBError(.symbolicLink)) { try await client.open(SMBItem(path: "share/a", kind: .symbolicLink)) }
        client.close()
        await #expect(throws: SMBError(.closed)) { try await client.open(known: "clip.mov") }
    }

    @Test("a file opened eagerly is ready, and a missing one is not opened", .needsFakeServer)
    func eager() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.opensFilesEagerly = true }
        let file = try await client.open(known: "clip.mov")
        #expect(try await server.counts()["CREATE"] == 1)
        _ = try await server.send("reset")
        try await file.expectContent(at: 0, count: 100)
        #expect(try await server.counts() == ["READ": 1, "MESSAGES": 1])
        let error = await #expect(throws: SMBError.self) { try await client.open(known: "missing.mov") }
        #expect(error?.code == .notFound)
    }

    @Test("preparing a file takes the opening out of the first read, also of an empty one", .needsFakeServer)
    func prepare() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let file = try await client.open(known: "empty.mov", size: 0)
        try await file.prepare()
        try await file.prepare()
        #expect(try await server.counts()["CREATE"] == 1)
        #expect(try await server.counts()["READ"] == nil)
    }

    @Test("a file keeps its client", .needsFakeServer)
    func lifetime() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        var file: SMBFile? = try await server.client().open("share/root.mov")
        try await file?.expectContent(at: 5, count: 100)
        file = nil
        try await waitUntil { try await server.clientCount() == 0 }
    }

    // MARK: Ranges

    @Test("a range is cut to the file, and nothing is asked for an empty one")
    func emptyRanges() async throws {
        let file = try await offline().open(known: "clip.mov", size: 100)
        #expect(try await file.read(5..<5).isEmpty)
        #expect(try await file.read(100..<200).isEmpty)
        #expect(try await file.read(-10..<0).isEmpty)
        for try await _ in file.chunks(in: 100..<200) { Issue.record("a chunk of nothing") }
        file.close()
        await #expect(throws: SMBError(.closed)) { try await file.read(5..<5) }
        await #expect(throws: SMBError(.closed)) { try await file.prepare() }
    }

    @Test("a read stops at the end of the file", .needsFakeServer)
    func end() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        let tail = file.size - 100
        #expect(try await file.read(tail..<file.size + 1_000) == FakeServer.content(offset: tail, count: 100))
    }

    @Test("a file that has become shorter is truncated, not cut", .needsFakeServer)
    func truncated() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(SMBItem(path: "share/root.mov", kind: .file, size: 1 << 20))
        try await file.expectContent(at: 0, count: 4_096)
        await #expect(throws: SMBError(.truncated)) { try await file.read(0..<8_192) }
        await #expect(throws: SMBError(.truncated)) { try await file.read(4_096..<4_097) }
    }

    // MARK: Large reads

    /// No READ can finish while the server holds its answers.
    @Test("a large read has several requests on their way", .needsFakeServer)
    func pipeline() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        #expect(file.readWindow == 256 << 10)
        try await file.expectContent(at: 8 << 20, count: 1 << 20)
        #expect(file.readWindow >= 512 << 10)
        _ = try await server.send("reset")
        _ = try await server.send("hold")
        let reading = Task { try await file.expectContent(at: 123, count: 4 << 20) }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 2 }
        _ = try await server.send("release")
        try await reading.value
        #expect(try await server.counts()["READ"] == 16)
        #expect(try await server.counts()["CREATE"] == nil)
    }

    @Test("a large read is complete when the server answers with less", .needsFakeServer)
    func shortAnswers() async throws {
        let server = try await FakeServer.start(arguments: ["--max-read", "65536"])
        defer { server.stop() }
        let client = server.client()
        try await client.open(known: "clip.mov").expectContent(at: 77, count: 4 << 20)
        #expect(try await server.counts()["READ"] == 64)
        try await client.open(known: "short.mov").expectContent(at: 77, count: 4 << 20)
    }

    @Test("many reads at once each get their own bytes", .needsFakeServer)
    func concurrentReads() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                group.addTask {
                    try await file.expectContent(
                        at: Int64(index) * 7_000_003, count: index.isMultiple(of: 10) ? 1 << 20 : 16 << 10,
                        priority: SMBPriority.allCases[index % SMBPriority.allCases.count]
                    )
                }
            }
            try await group.waitForAll()
        }
        #expect(try await server.counts()["CREATE"] == 1)
    }

    /// The memory is that of the READs, so it must belong to the caller alone.
    @Test("the bytes stay when everything else is gone, and may be changed", .needsFakeServer)
    func ownership() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        var data = try await server.client().open(known: "clip.mov").read(0..<1 << 20)
        try await waitUntil { try await server.clientCount() == 0 }
        let copy = data
        data[0] = 0xFF
        data.append(1)
        #expect(data[0] == 0xFF && data.count == 1 << 20 + 1)
        let isUnchanged = copy == FakeServer.content(offset: 0, count: 1 << 20)
        #expect(isUnchanged)
    }

    // MARK: Cancelling

    @Test("a cancelled task does not read")
    func cancelledBefore() async throws {
        let file = try await offline().open(known: "clip.mov")
        let reading = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await file.read(0..<100)
        }
        await #expect(throws: SMBError(.cancelled)) { try await reading.value }
    }

    @Test("a read cancelled before it is sent is never sent", .needsFakeServer)
    func cancelledInLine() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("mute")
        let file = try await server.client().open(known: "clip.mov")
        let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<100) }
        try await waitUntil { try await server.counts()["NEGOTIATE"] == 1 }
        let started = ContinuousClock.now
        reading.cancel()
        let ending = await reading.value
        #expect(ending.error == SMBError(.cancelled))
        #expect(ending.time - started < .milliseconds(500))
        _ = try await server.send("unmute")
        _ = try await server.send("drop")
        try await file.expectContent(at: 9, count: 100)
        #expect(try await server.counts()["READ"] == 1)
    }

    /// The READs are still on their way when their callers are gone, and write
    /// into memory that must still be there.
    @Test("reads cancelled on their way return at once and disturb nothing", .needsFakeServer)
    func cancelledOnTheWire() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        try await file.expectContent(at: 0, count: 1 << 20)
        for round in 0..<10 {
            _ = try await server.send("reset")
            _ = try await server.send("hold")
            let readings = (0..<4).map { index in
                Ending.of { () throws(SMBError) in _ = try await file.read(Int64(index) << 20..<Int64(index + 1) << 20) }
            }
            try await waitUntil { try await server.counts()["READ"] ?? 0 >= 2 }
            let started = ContinuousClock.now
            for reading in readings { reading.cancel() }
            for reading in readings {
                let ending = await reading.value
                #expect(ending.error == SMBError(.cancelled))
                #expect(ending.time - started < .milliseconds(500))
            }
            let next = Task { try await file.expectContent(at: Int64(round) + 3, count: 1 << 20) }
            _ = try await server.send("release")
            try await next.value
        }
        #expect(try await server.counts()["NEGOTIATE"] == nil)
    }

    /// Their memory is written to until the context is destroyed.
    @Test("a client released with cancelled reads on their way takes them along", .needsFakeServer)
    func releasedOnTheWire() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        for _ in 0..<10 {
            do {
                let file = try await server.client().open(known: "clip.mov")
                try await file.expectContent(at: 0, count: 1 << 20)
                let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<64 << 20) }
                try await Task.sleep(for: .milliseconds(5))
                reading.cancel()
                _ = await reading.value
            }
            try await waitUntil { try await server.clientCount() == 0 }
        }
    }

    // MARK: Closing

    @Test("closing ends reads on their way at once", .needsFakeServer, arguments: ["file", "client"])
    func closing(what: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        var delays: [Duration] = []
        for round in 1...15 {
            let file = try await server.client().open(known: "stuck.mov")
            let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<100) }
            try await waitUntil { try await server.counts()["READ"] == round }
            let started = ContinuousClock.now
            if what == "file" { file.close() } else { file.client.close() }
            let ending = await reading.value
            #expect(ending.error == SMBError(.closed))
            await #expect(throws: SMBError(.closed)) { try await file.read(0..<100) }
            delays.append(ending.time - started)
        }
        #expect(delays.sorted()[7] < .milliseconds(10), "the median of \(delays)")
        try await waitUntil { try await server.clientCount() == 0 }
    }

    @Test("reconnecting cuts off a hanging read, which is tried once more", .needsFakeServer)
    func reconnecting() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let file = try await client.open(known: "stuck.mov")
        let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<100) }
        try await waitUntil { try await server.counts()["READ"] == 1 }
        client.reconnect()
        try await waitUntil { try await server.counts()["READ"] == 2 }
        #expect(try await server.clientCount() == 1)
        client.reconnect()
        #expect(await reading.value.error == SMBError(.connectionLost))
        try await client.open(known: "clip.mov").expectContent(at: 0, count: 100)
    }

    @Test("reconnecting does not end a healthy read", .needsFakeServer)
    func reconnectingAHealthyRead() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let file = try await client.open(known: "clip.mov")
        try await file.prepare()
        _ = try await server.send("rate 40")
        let reading = Task { try await file.expectContent(at: 3, count: 8 << 20) }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 4 }
        client.reconnect()
        try await reading.value
        #expect(try await server.counts()["NEGOTIATE"] == 2)
    }

    @Test("idle connections are closed, those in use later or not at all", .needsFakeServer)
    func idleConnections() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let file = try await client.open(known: "clip.mov")
        try await file.expectContent(at: 0, count: 100)
        client.closeIdleConnections()
        try await file.expectContent(at: 0, count: 100)
        #expect(try await server.counts()["NEGOTIATE"] == 1, "a file is open")
        let started = ContinuousClock.now
        file.close()
        try await waitUntil { try await server.clientCount() == 0 }
        #expect(ContinuousClock.now - started < .seconds(5))
        try await client.open(known: "clip.mov").expectContent(at: 0, count: 100)
        try await waitUntil { try await server.counts()["CLOSE"] == 2 }
        client.closeIdleConnections()
        try await waitUntil { try await server.clientCount() == 0 }
    }
}
