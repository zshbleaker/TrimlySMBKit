import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("How much a READ asks for")
struct SMBReadSizeTests {
    private let block = SMBReadWindow.quantum
    private let small = SMBReadSize.small

    @Test("a link that is not slow gets whole blocks, however many")
    func fast() {
        var size = SMBReadSize()
        size.answered(after: 0.05, count: block, alone: true, timeout: 8)
        size.answered(after: 0.01, count: 100, alone: true, timeout: 8) // mostly round trip
        size.answered(after: 5, count: 100, alone: true, timeout: 8) // a disk that slept
        size.answered(after: 7, count: small, alone: false, timeout: 8) // behind many others
        #expect(!size.isReduced)
        #expect(size.limit == block)
        #expect(size.admits(block, beside: 8 << 20))
        #expect(size.admitsFile(with: 8 << 20))
    }

    @Test("a block that ran out of time makes the next READs small, two at a time and one for each file")
    func expired() {
        var size = SMBReadSize()
        size.expired(small)
        #expect(!size.isReduced, "a small READ that hangs says nothing about the rate")
        size.expired(block)
        #expect(size.limit == small)
        #expect(size.admits(small, beside: small))
        #expect(!size.admits(small, beside: small + 1))
        #expect(size.admitsFile(with: small - 1))
        #expect(!size.admitsFile(with: small))
    }

    @Test("a small READ that took too long for a block tells before one is lost")
    func foreseen() {
        var size = SMBReadSize()
        size.answered(after: 2.62, count: small, alone: true, timeout: 8) // 25 KB/s
        #expect(size.isReduced)
        size.answered(after: 1.5, count: small, alone: true, timeout: 8) // 44 KB/s: a block fits, two do not
        #expect(size.isReduced)
        size.answered(after: 0, count: 0, alone: true, timeout: 8) // the end of the file
        #expect(size.isReduced)
        // A stream leaves the link no gap, so its READs have to tell as well.
        size.answered(after: 0.3, count: small, alone: false, timeout: 8)
        #expect(!size.isReduced)
    }
}

/// The rates are so low that only the size of the READs decides whether they come
/// in time.
@Suite("Reading over a very slow link", .timeLimit(.minutes(2)), .needsFakeServer)
struct SMBSlowLinkTests {
    /// 256 KiB take 10.5 s, and one request has 8.
    @Test("a block that does not arrive in one request's time arrives in parts", arguments: [false, true])
    func slow(isKnown: Bool) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client { $0.requestTimeout = .seconds(8) }.open("share/slow.mov")
        _ = try await server.send("rate 0.025")
        if isKnown { try await file.expectContent(at: 0, count: 64 << 10) }
        _ = try await server.send("reset")
        try await file.expectContent(at: 64 << 10, count: 256 << 10)
        let counts = try await server.counts()
        #expect(counts["READ"] == (isKnown ? 4 : 5))
        #expect(counts["NEGOTIATE"] == (isKnown ? nil : 1))
    }

    /// 100 KB/s: a block takes 2.6 s, a part of it 0.7 s. The parts are the one
    /// repetition of what was lost, so none of them has another.
    @Test("a server that falls silent halfway ends the read within one request's time")
    func silentHalfway() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client { $0.requestTimeout = .seconds(2) }.open("share/slow.mov")
        _ = try await server.send("rate 0.1")
        _ = try await server.send("reset")
        let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<256 << 10) }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 3 }
        let silent = ContinuousClock.now
        _ = try await server.send("mute")
        let ending = await reading.value
        #expect(ending.error == SMBError(.timedOut))
        #expect(ending.time - silent < .seconds(6))
        #expect(try await server.counts()["NEGOTIATE"] == 1, "a second repetition")
    }

    /// Nor does the one that hangs take the others with it, also when it is the
    /// first to be opened again.
    @Test("a file that keeps getting answers does not hide one that gets none", arguments: [false, true])
    func stuckBesideOthers(stuckFirst: Bool) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client { $0.requestTimeout = .seconds(2) }
        let (file, stuck) = try await (client.open("share/clip.mov"), client.open("share/stuck.mov"))
        _ = try await server.send("rate 0.1")
        let started = ContinuousClock.now
        func hang() -> EndingTask { Ending.of { () throws(SMBError) in _ = try await stuck.read(0..<256 << 10) } }
        func copy() -> Task<Void, any Error> {
            Task { for index in 0..<12 { try await file.expectContent(at: Int64(index) << 16, count: 64 << 10) } }
        }
        func firstIsSent() async throws { try await waitUntil { try await server.counts()["READ"] == 1 } }
        let (hanging, copying): (EndingTask, Task<Void, any Error>)
        if stuckFirst {
            hanging = hang()
            try await firstIsSent()
            copying = copy()
        } else {
            copying = copy()
            try await firstIsSent()
            hanging = hang()
        }
        let ending = await hanging.value
        #expect(ending.error == SMBError(.timedOut))
        #expect(ending.time - started < .seconds(10))
        try await copying.value
    }

    /// Whole blocks are 16 READs. A busy machine may need a few small ones more.
    @Test("a fast link goes back to whole blocks after small READs")
    func recovers() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client { $0.requestTimeout = .seconds(4) }.open("share/clip.mov")
        try await file.expectContent(at: 0, count: 4 << 20)
        #expect(try await server.counts()["READ"] == 16)
        _ = try await server.send("rate 0.05")
        try await file.expectContent(at: 0, count: 64 << 10)
        _ = try await server.send("rate 0")
        _ = try await server.send("reset")
        try await file.expectContent(at: 0, count: 4 << 20)
        let count = try await server.counts()["READ"] ?? 0
        #expect(count >= 17 && count <= 20)
    }
}
