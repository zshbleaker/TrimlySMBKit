/// How many bytes a connection should have on their way at once, for all its
/// files together.
///
/// Opening a file, which moves almost no data, tells the round trip. The rate is
/// what arrives while reads are out, over the time they are out, so that reads
/// that overlap are not each charged for the whole time.
struct SMBReadWindow {
    static let quantum = 256 << 10
    static let ceiling = 8 << 20

    /// Always a whole number of quanta, and at least one.
    private(set) var limit = quantum
    private var roundTrip: Double?
    private var rate: Double?
    /// Since when reads have been out, or were last counted.
    private var start: Double?
    private var bytes = 0

    /// A file was opened within `seconds`.
    mutating func opened(seconds: Double) {
        roundTrip = min(roundTrip ?? seconds, seconds)
    }

    mutating func sent(at now: Double) {
        if start == nil { start = now }
    }

    /// `count` bytes have arrived together. `isIdle`: no other read is out.
    mutating func delivered(_ count: Int, at now: Double, isIdle: Bool) {
        bytes += count
        let elapsed = now - (start ?? now)
        guard isIdle || elapsed >= 0.1 else { return }
        defer {
            bytes = 0
            start = isIdle ? nil : now
        }
        guard elapsed > 0, let roundTrip else { return }
        // A small read on its own is mostly round trip, so it says nothing about
        // the rate. Without an estimate, let a few of them overlap.
        guard bytes >= Self.quantum else {
            if rate == nil { limit = 2 * Self.quantum }
            return
        }
        let sample = Double(bytes) / elapsed
        let smoothed = rate.map { 0.7 * $0 + 0.3 * sample } ?? sample
        rate = smoothed
        observe(bytesPerSecond: smoothed, roundTrip: roundTrip)
    }

    /// Twice what fits into a round trip, and two blocks to refill from. Never
    /// more than what takes about a second, so that something urgent does not
    /// wait behind a long queue on a slow link.
    mutating func observe(bytesPerSecond: Double, roundTrip: Double) {
        let block = Double(Self.quantum)
        let target = 2 * block + 2 * bytesPerSecond * roundTrip
        let bounded = max(block, min(Double(Self.ceiling), bytesPerSecond, target))
        limit = Int(bounded / block) * Self.quantum
    }
}
