import Testing
@testable import TrimlySMBKit

@Suite("Read window")
struct SMBReadWindowTests {
    @Test("it starts with one block, and stays there on a slow link")
    func slowLink() {
        var window = SMBReadWindow()
        #expect(window.limit == 256 << 10)
        window.observe(bytesPerSecond: 200_000, roundTrip: 0.040)
        #expect(window.limit == 256 << 10)
    }

    @Test("it is never more than 8 MiB")
    func ceiling() {
        var window = SMBReadWindow()
        window.observe(bytesPerSecond: 1e9, roundTrip: 1)
        #expect(window.limit == 8 << 20)
    }

    @Test("both the round trip and the rate change it")
    func roundTripAndRate() {
        var window = SMBReadWindow()
        window.observe(bytesPerSecond: 40e6, roundTrip: 0.005)
        let near = window.limit
        window.observe(bytesPerSecond: 40e6, roundTrip: 0.040)
        let far = window.limit
        #expect(near >= 512 << 10)
        #expect(far > near)
        window.observe(bytesPerSecond: 10e6, roundTrip: 0.040)
        #expect(window.limit < far)
    }

    /// Eight reads of 100 ms each, all at once, are 20 MB/s and not 2.5.
    @Test("reads that overlap are measured together")
    func overlap() {
        var together = SMBReadWindow()
        together.answered(after: 0.05, bytes: 0)
        for _ in 0..<8 { together.sent(at: 0) }
        for index in 0..<8 { together.delivered(256 << 10, at: index < 7 ? 0.09 : 0.1, isIdle: index == 7) }
        var expected = SMBReadWindow()
        expected.observe(bytesPerSecond: Double(8 * 256 << 10) / 0.1, roundTrip: 0.05)
        #expect(together.limit == expected.limit)
    }

    @Test("a small read lets a few overlap, but does not undo an estimate")
    func smallReads() {
        var window = SMBReadWindow()
        window.answered(after: 0.01, bytes: 0)
        window.sent(at: 1)
        window.delivered(16 << 10, at: 1.01, isIdle: true)
        #expect(window.limit == 512 << 10)
        window.sent(at: 2)
        window.delivered(4 << 20, at: 2.05, isIdle: true)
        let measured = window.limit
        #expect(measured > 512 << 10)
        window.sent(at: 3)
        window.delivered(16 << 10, at: 3.01, isIdle: true)
        #expect(window.limit == measured)
    }

    // MARK: The round trip

    /// A connection that opened a file within `open` seconds and reads without a
    /// pause from then on, with the whole window on its way.
    private struct Stream {
        var window = SMBReadWindow()
        let rate: Double
        let roundTrip: Double
        private(set) var now = 0.0
        private var sent: [(at: Double, arrival: Double, foundLinkEmpty: Bool)] = []

        init(open: Double, rate: Double, roundTrip: Double) {
            self.rate = rate
            self.roundTrip = roundTrip
            window.answered(after: open, bytes: 0)
        }

        /// Returns the window after each answer.
        mutating func read(blocks: Int) -> [Int] {
            let block = SMBReadWindow.quantum
            return (0..<blocks).map { _ in
                while sent.count * block < window.limit {
                    let start = max(sent.last?.arrival ?? 0, now + roundTrip)
                    sent.append((now, start + Double(block) / rate, sent.isEmpty))
                    window.sent(at: now)
                }
                let read = sent.removeFirst()
                now = read.arrival
                if read.foundLinkEmpty { window.answered(after: now - read.at, bytes: block) }
                window.delivered(block, at: now, isIdle: sent.isEmpty)
                return window.limit
            }
        }
    }

    @Test("a late OPEN does not enlarge the window of what follows", arguments: [
        (5e6, 512 << 10), (12e6, 512 << 10), (100e6, 1_280 << 10),
    ])
    func lateOpen(rate: Double, expected: Int) {
        for open in [0.004, 0.2, 3] {
            var stream = Stream(open: open, rate: rate, roundTrip: 0.004)
            // About two seconds.
            #expect(stream.read(blocks: Int(2 * rate) / SMBReadWindow.quantum).last == expected, "OPEN took \(open) s")
        }
    }

    /// While the window is small, so is the rate. Taken for that of the link, it
    /// makes a READ look as if all of its time went into its bytes.
    @Test("a distant fast link gets the window it needs, late OPEN or not", arguments: [
        (100e6, 0.03), (50e6, 0.03), (110e6, 0.01), (10e6, 0.15),
    ])
    func distantLink(rate: Double, roundTrip: Double) {
        for open in [roundTrip, 3] {
            var stream = Stream(open: open, rate: rate, roundTrip: roundTrip)
            let limits = stream.read(blocks: Int(4 * rate) / SMBReadWindow.quantum)
            #expect(limits == limits.sorted(), "the window shrank on its way up")
            let needed = Int(rate * roundTrip)
            #expect(limits.last ?? 0 >= 2 * needed && limits.last ?? 0 <= 2 * needed + 3 * SMBReadWindow.quantum)
        }
    }

    /// Reads that do not fill the link say nothing about what their bytes take.
    @Test("a player that asks for little at a time keeps what a full link has shown")
    func pacedReads() {
        var stream = Stream(open: 0.03, rate: 50e6, roundTrip: 0.03)
        let filled = stream.read(blocks: 800).last
        var window = stream.window
        var now = stream.now + 10 // whatever was out has arrived
        window.delivered(0, at: now, isIdle: true)
        let duration = 0.03 + Double(SMBReadWindow.quantum) / 50e6
        for _ in 0..<2 * SMBReadWindow.memory {
            window.sent(at: now)
            now += duration
            window.answered(after: duration, bytes: SMBReadWindow.quantum)
            window.delivered(SMBReadWindow.quantum, at: now, isIdle: true)
            now += 1
        }
        // The rate has fallen, the round trip has not.
        var expected = SMBReadWindow()
        expected.observe(bytesPerSecond: Double(SMBReadWindow.quantum) / duration, roundTrip: 0.03)
        #expect(window.limit == expected.limit)
        #expect(window.limit < filled ?? 0)
    }

    @Test("a server that has become slower to answer is noticed after a few answers")
    func memory() {
        var window = SMBReadWindow()
        func limit(at now: Double) -> Int {
            window.sent(at: now)
            window.delivered(4 << 20, at: now + 0.1, isIdle: true)
            return window.limit
        }
        window.answered(after: 0.005, bytes: 0)
        let near = limit(at: 1)
        for _ in 1..<SMBReadWindow.memory { window.answered(after: 0.05, bytes: 0) }
        #expect(limit(at: 2) == near, "one quick answer among a few is enough")
        window.answered(after: 0.05, bytes: 0)
        #expect(limit(at: 3) > near)
    }
}
