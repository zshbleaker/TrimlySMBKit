/// How many bytes a connection should have on their way at once, for all its
/// files together.
///
/// The rate is what arrives while reads are out, over the time they are out, so
/// that reads that overlap are not each charged for the whole time.
///
/// The round trip is what is left of an answer's time without that of its own
/// bytes. Only a request that found the link empty tells it, because any other
/// answer has waited behind the bytes of others. A disk that has to spin up or a
/// radio that sleeps makes an answer late, never early, so the quickest of the
/// last few counts. That is an OPEN as a rule, which brings no bytes, and a READ
/// when the OPEN was late. What the bytes took is worked out anew each time, not
/// when the answer comes: the first estimates of the rate are far too low, and a
/// round trip that came out too short for good would keep the window small, and
/// with it the rate.
struct SMBReadWindow {
    static let quantum = 256 << 10
    static let ceiling = 8 << 20
    /// How many answers the round trip is taken from. Enough that a few slow ones
    /// in a row do not make the window too large, few enough that a server that
    /// has become slower to answer is noticed. A count and not an age, because a
    /// stream without a gap brings no new ones for as long as it runs.
    static let memory = 8

    /// Always a whole number of quanta, and at least one.
    private(set) var limit = quantum
    /// The time and the bytes of answers to requests that found the link empty.
    private var answers: [(seconds: Double, bytes: Int)] = []
    private var rate: Double?
    /// The highest `rate` so far. Reads that do not fill the link lower the rate,
    /// but not what their bytes take.
    private var peak = 0.0
    /// Since when reads have been out, or were last counted.
    private var start: Double?
    private var bytes = 0

    /// A request that was sent while no READ was out took `seconds` and brought
    /// `bytes` of a file, 0 for an OPEN.
    mutating func answered(after seconds: Double, bytes: Int) {
        answers.append((seconds, bytes))
        if answers.count > Self.memory { answers.removeFirst() }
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
        guard elapsed > 0 else { return }
        // A small read on its own is mostly round trip, so it says nothing about
        // the rate. Without an estimate, let a few of them overlap.
        guard bytes >= Self.quantum else {
            if rate == nil { limit = 2 * Self.quantum }
            return
        }
        let sample = Double(bytes) / elapsed
        let smoothed = rate.map { 0.7 * $0 + 0.3 * sample } ?? sample
        rate = smoothed
        peak = max(peak, smoothed)
        guard let quickest = answers.min(by: { $0.seconds < $1.seconds }) else { return }
        observe(bytesPerSecond: smoothed, roundTrip: max(quickest.seconds - Double(quickest.bytes) / peak, 0))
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
