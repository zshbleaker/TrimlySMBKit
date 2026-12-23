import Testing
@testable import SMBProbeCore

/// A file of 100 s of picture at 1000 bytes a second.
@Suite("The buffer of a player")
struct PlaybackBufferTests {
    private var buffer = PlaybackBuffer(size: 100_000, bytesPerSecond: 1_000)

    /// Asks for and receives `count` bytes.
    private mutating func deliver(_ count: Int, at time: Double) {
        let range = buffer.request(count, ahead: 1_000)
        if let range { buffer.received(range, at: time) }
    }

    @Test("playing starts once two seconds are there")
    mutating func start() {
        deliver(1_000, at: 0.4)
        #expect(buffer.state == .starting && buffer.startTime == nil)
        deliver(1_000, at: 0.7)
        #expect(buffer.state == .playing && buffer.startTime == 0.7)
        #expect(buffer.bufferedSeconds == 2)
    }

    @Test("a buffer that runs out stalls until two seconds are there again")
    mutating func stall() {
        deliver(3_000, at: 1)
        buffer.advance(to: 6)
        // Three seconds were there, so it ran out at 4.
        #expect(buffer.state == .stalled(since: 4))
        #expect(buffer.stalls == 1 && buffer.smallestBuffer == 0 && buffer.playhead == 3_000)
        deliver(1_000, at: 6.5)
        #expect(buffer.state == .stalled(since: 4))
        deliver(1_000, at: 7)
        #expect(buffer.state == .playing && buffer.stalls == 1 && buffer.stalledSeconds == 3)
    }

    @Test("a stall that is going on at the end counts")
    mutating func stallAtTheEnd() {
        deliver(2_000, at: 0)
        buffer.finish(at: 5)
        #expect(buffer.stalls == 1 && buffer.stalledSeconds == 3)
        buffer.finish(at: 5)
        #expect(buffer.stalledSeconds == 3)
    }

    @Test("the smallest buffer is taken after the connection has had time to fill it")
    mutating func smallest() {
        deliver(2_000, at: 0)
        deliver(8_000, at: 0.1)
        buffer.advance(to: 0.9)
        #expect(buffer.smallestBuffer == nil)
        buffer.advance(to: 4)
        #expect(buffer.smallestBuffer == 6)
        deliver(5_000, at: 7)
        // Sampled before the arrival, which is when it is lowest.
        #expect(buffer.smallestBuffer == 3)
        #expect(buffer.stalls == 0)
    }

    @Test("bytes count once those in front of them are there")
    mutating func outOfOrder() throws {
        let (next, afterThat) = (buffer.request(1_500, ahead: 10), buffer.request(1_500, ahead: 10))
        let first = try #require(next)
        let second = try #require(afterThat)
        buffer.received(second, at: 0.1)
        #expect(buffer.bufferedSeconds == 0 && buffer.state == .starting)
        buffer.received(first, at: 0.2)
        #expect(buffer.bufferedSeconds == 3 && buffer.startTime == 0.2)
    }

    @Test("a jump empties the buffer and the time to go on is measured")
    mutating func jump() throws {
        deliver(5_000, at: 0)
        let asked = buffer.request(1_000, ahead: 10)
        let old = try #require(asked)
        buffer.jump(to: 50_000, at: 1)
        #expect(buffer.state == .resuming(since: 1) && buffer.bufferedSeconds == 0 && buffer.playhead == 50_000)
        // Asked for before the jump, so of no use now.
        buffer.received(old, at: 1.1)
        #expect(buffer.bufferedSeconds == 0)
        let afterJump = buffer.request(1_000, ahead: 10)
        #expect(afterJump == 50_000..<51_000)
        buffer.received(50_000..<51_000, at: 1.2)
        deliver(1_000, at: 1.5)
        #expect(buffer.state == .playing && buffer.resumeTime == 0.5 && buffer.stalls == 0)
        #expect(buffer.startTime == 0)
    }

    @Test("a jump ends a stall")
    mutating func jumpFromStall() {
        deliver(2_000, at: 0)
        buffer.advance(to: 3)
        buffer.jump(to: 50_000, at: 4)
        #expect(buffer.stalls == 1 && buffer.stalledSeconds == 2)
    }

    @Test("asking goes on up to ten seconds ahead of the playhead")
    mutating func ahead() {
        var asked: [Range<Int64>] = []
        while let range = buffer.request(3_000, ahead: 10) { asked.append(range) }
        #expect(asked == [0..<3_000, 3_000..<6_000, 6_000..<9_000, 9_000..<12_000])
        #expect(asked.map { buffer.isDue($0, within: 3) } == [true, false, false, false])
        for range in asked { buffer.received(range, at: 0) }
        buffer.advance(to: 2.5)
        let further = buffer.request(3_000, ahead: 10)
        #expect(further == 12_000..<15_000)
    }

    @Test("the end of a file is no stall")
    func end() {
        var short = PlaybackBuffer(size: 1_500, bytesPerSecond: 1_000)
        let range = short.request(4_000, ahead: 10)
        let none = short.request(4_000, ahead: 10)
        #expect(range == 0..<1_500 && none == nil)
        short.received(0..<1_500, at: 0.5)
        // Less than two seconds, but all there is.
        #expect(short.startTime == 0.5)
        short.finish(at: 10)
        #expect(short.state == .ended && short.stalls == 0 && short.smallestBuffer == nil)
    }
}
