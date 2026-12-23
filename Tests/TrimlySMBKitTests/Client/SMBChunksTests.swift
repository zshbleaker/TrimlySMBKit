import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("Chunks of a file", .timeLimit(.minutes(1)), .needsFakeServer)
struct SMBChunksTests {
    @Test("chunks come in order and cover the range")
    func content() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov", size: 10_000_000)
        let chunks = file.chunks(in: 1_234_567..<20_000_000, chunkSize: 1_000_000, priority: .background)
        // Each loop reads anew.
        for _ in 0..<2 {
            var offset: Int64 = 1_234_567
            for try await chunk in chunks {
                #expect(chunk.count == min(1_000_000, Int(10_000_000 - offset)))
                let isRight = chunk == FakeServer.content(offset: offset, count: chunk.count)
                #expect(isRight, "wrong bytes at \(offset)")
                offset += Int64(chunk.count)
            }
            #expect(offset == 10_000_000)
        }
        #expect(try await server.counts()["CREATE"] == 1)
    }

    /// A READ for each chunk made 1,024 of them for 256 KiB in chunks of 256
    /// bytes, and took a second for what one READ brings in a millisecond.
    @Test("small chunks are cut from larger reads", arguments: [
        (1, 5), (100, 5), (4_096, 5), (40_000, 8), (64 << 10, 5), (256 << 10, 2),
    ])
    func smallChunks(size: Int, reads: Int) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        let count = 300_001 // no multiple of any size but 1
        var (content, sizes, starts) = (Data(), Set<Int>(), Set<Int>())
        for try await chunk in file.chunks(in: 77..<77 + Int64(count), chunkSize: size) {
            #expect(sizes.isEmpty || sizes == [size], "only the last one may be shorter")
            sizes.insert(chunk.count)
            starts.insert(chunk.startIndex)
            content.append(chunk)
        }
        let isRight = content == FakeServer.content(offset: 77, count: count)
        #expect(isRight)
        #expect(sizes == [size, size == 1 ? 1 : count % size])
        #expect(starts == [0])
        #expect(try await server.counts()["READ"] == reads)
    }

    @Test("a chunk may be as large as a number can be")
    func largestChunk() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        var chunks = file.chunks(in: 1..<8, chunkSize: .max).makeAsyncIterator()
        #expect(try await chunks.next() == Data([1, 2, 3, 4, 5, 6, 7]))
        #expect(try await chunks.next() == nil)
    }

    /// The window grows to several MiB on this link, more than fits into so many
    /// reads of this size.
    @Test("no more than so many reads are ahead, whatever the window")
    func boundedCount() async throws {
        let server = try await FakeServer.start(arguments: ["--rtt", "50"])
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        for _ in 0..<3 { _ = try await file.read(0..<32 << 20) }
        _ = try await server.send("reset")
        var chunks = file.chunks(chunkSize: 33_000).makeAsyncIterator()
        _ = try await chunks.next()
        var seen = -1
        while case let count = try await server.counts()["READ"] ?? 0, count != seen {
            seen = count
            try await Task.sleep(for: .milliseconds(500))
        }
        #expect(seen <= SMBReadAhead.maximumCount + 1)
    }

    /// Without a limit the server would see all 256 MiB requested.
    @Test("a slow reader has about a window ahead and no more")
    func boundedReadAhead() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov", size: 256 << 20)
        var chunks = file.chunks(chunkSize: 256 << 10).makeAsyncIterator()
        for _ in 0..<20 { _ = try await chunks.next() }
        for used in 21...25 {
            try await Task.sleep(for: .milliseconds(100))
            let requested = try await server.counts()["READ"] ?? 0
            #expect(requested >= used, "nothing was read ahead")
            // The largest window, because the present one may have shrunk since.
            #expect(requested <= used + SMBReadWindow.ceiling / (256 << 10) + 1)
            _ = try await chunks.next()
        }
    }

    @Test("several chunks are on their way at once")
    func pipeline() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        var chunks = file.chunks(chunkSize: 64 << 10).makeAsyncIterator()
        for _ in 0..<20 { _ = try await chunks.next() }
        _ = try await server.send("reset")
        _ = try await server.send("hold")
        // Uses up what has arrived. The rest needs the server.
        let reading = Task { for try await _ in file.chunks(in: 500 << 20..<504 << 20, chunkSize: 64 << 10) {} }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 4 }
        _ = try await server.send("release")
        try await reading.value
    }

    @Test("leaving the loop or cancelling its task ends the reads", arguments: ["break", "cancel"])
    func leaving(how: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        _ = try await server.send("rate 10")
        let received = Notes<Int>()
        let reading = Ending.of { () throws(SMBError) in
            for try await chunk in file.chunks(chunkSize: 1 << 20) {
                received.add(chunk.count)
                if how == "break", received.all.count == 2 { break }
            }
        }
        try await waitUntil { received.all.count >= 2 }
        let started = ContinuousClock.now
        reading.cancel()
        let ending = await reading.value
        #expect(ending.error == (how == "break" ? nil : SMBError(.cancelled)))
        #expect(ending.time - started < .milliseconds(500))
        // What had been sent is finished, and nothing follows.
        try await Task.sleep(for: .milliseconds(300))
        let count = try await server.counts()["READ"]
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await server.counts()["READ"] == count)
        _ = try await server.send("rate 0")
        try await file.expectContent(at: 5, count: 1 << 20)
    }

    /// The size says there is more than the file has.
    @Test("an error in the middle comes after what was good, and ends the sequence")
    func errorInTheMiddle() async throws {
        let server = try await FakeServer.start(arguments: ["--size", "3000000"])
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov", size: 100_000_000)
        var chunks = file.chunks(chunkSize: 1_000_000).makeAsyncIterator()
        for index in 0..<3 {
            let chunk = try await chunks.next()
            let isRight = chunk == FakeServer.content(offset: Int64(index) * 1_000_000, count: 1_000_000)
            #expect(isRight)
        }
        do throws(SMBError) {
            _ = try await chunks.next()
            Issue.record("there is no fourth chunk")
        } catch {
            #expect(error == SMBError(.truncated))
        }
        #expect(try await chunks.next() == nil)
    }

    @Test("closing the file ends the sequence")
    func closing() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let file = try await server.client().open(known: "clip.mov")
        _ = try await server.send("rate 10")
        await #expect(throws: SMBError(.closed)) {
            for try await _ in file.chunks() { file.close() }
        }
    }
}
