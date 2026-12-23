import Testing
@testable import SMBProbeCore

@Suite("The arithmetic of the measurements")
struct StatisticsTests {
    @Test("a percentile lies between two values in proportion")
    func percentiles() {
        #expect(ProbeStatistics.median([4, 1, 3, 2]) == 2.5)
        #expect(ProbeStatistics.median([5, 1, 3]) == 3)
        #expect(ProbeStatistics.median([7]) == 7)
        #expect(ProbeStatistics.percentile(95, of: Array(stride(from: 0.0, through: 100, by: 1))) == 95)
        #expect(ProbeStatistics.percentile(95, of: [0, 10]) == 9.5)
        #expect(ProbeStatistics.percentile(0, of: [3, 1, 2]) == 1)
        #expect(ProbeStatistics.percentile(100, of: [3, 1, 2]) == 3)
        #expect(ProbeStatistics.median([]) == nil)
    }

    @Test("the same seed reads the same places")
    func sameSeed() {
        var first = ProbeRandom(seed: 7), second = ProbeRandom(seed: 7), other = ProbeRandom(seed: 8)
        let places = (0..<50).map { _ in first.offset(in: 1 << 30, length: 16_384) }
        #expect(places == (0..<50).map { _ in second.offset(in: 1 << 30, length: 16_384) })
        #expect(places != (0..<50).map { _ in other.offset(in: 1 << 30, length: 16_384) })
        // The first number of SplitMix64 from seed 0, so that the places do not
        // change with a new version of Swift.
        var zero = ProbeRandom(seed: 0)
        #expect(zero.next() == 0xE220_A839_7B1D_CDAF)
    }

    @Test("a place leaves room for the read", arguments: [Int64(16_384), 16_385, 40_000, 1 << 22])
    func inside(size: Int64) {
        var random = ProbeRandom(seed: 3)
        let places = (0..<2_000).map { _ in random.offset(in: size, length: 16_384) }
        #expect(places.allSatisfy { $0 >= 0 && $0 % 4_096 == 0 && $0 + 16_384 <= size })
        #expect(places.max() == (size - 16_384) / 4_096 * 4_096)
    }

    @Test("a file with no room to choose is read from its start")
    func noRoom() {
        var random = ProbeRandom(seed: 3)
        #expect(random.offset(in: 100, length: 16_384) == 0)
        #expect(random.offset(in: 0, length: 0) == 0)
    }
}
