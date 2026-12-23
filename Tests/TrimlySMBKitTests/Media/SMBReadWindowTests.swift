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
        together.opened(seconds: 0.05)
        for _ in 0..<8 { together.sent(at: 0) }
        for index in 0..<8 { together.delivered(256 << 10, at: index < 7 ? 0.09 : 0.1, isIdle: index == 7) }
        var expected = SMBReadWindow()
        expected.observe(bytesPerSecond: Double(8 * 256 << 10) / 0.1, roundTrip: 0.05)
        #expect(together.limit == expected.limit)
    }

    @Test("a small read lets a few overlap, but does not undo an estimate")
    func smallReads() {
        var window = SMBReadWindow()
        window.opened(seconds: 0.01)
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
}
