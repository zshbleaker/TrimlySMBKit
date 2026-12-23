/// What a player has buffered and when it can play, without a player: bytes
/// arrive, and are used up at a fixed rate.
///
/// Playing starts once ``startSeconds`` are buffered. When the buffer runs out,
/// it stalls until as much is there again. Times are seconds since the start of
/// the run and only go forward.
public struct PlaybackBuffer: Sendable {
    public enum State: Equatable, Sendable {
        /// Before the first picture.
        case starting
        case playing
        /// After a jump, before playing goes on.
        case resuming(since: Double)
        /// The buffer ran out.
        case stalled(since: Double)
        /// The end of the file has been played.
        case ended
    }

    /// What has to be buffered before playing starts or goes on.
    public static let startSeconds = 2.0
    /// How long after starting to play the buffer is not yet held against the
    /// connection, which has not had time to fill it.
    public static let settleSeconds = 1.0

    public private(set) var state = State.starting
    /// The byte that is being played.
    public private(set) var playhead = 0.0
    /// When playing started. `nil` if it never did before a jump.
    public private(set) var startTime: Double?
    /// How long it took to play again after the jump.
    public private(set) var resumeTime: Double?
    public private(set) var stalls = 0
    public private(set) var stalledSeconds = 0.0
    /// The least that was buffered while playing, in seconds. `nil` if playing
    /// never went on long enough to tell.
    public private(set) var smallestBuffer: Double?

    private let size: Int64
    private let bytesPerSecond: Double
    /// Up to here the file has arrived without a gap.
    private var received: Int64 = 0
    /// Up to here it has been asked for.
    private var requested: Int64 = 0
    /// Ranges that arrived before the one in front of them, by their start.
    private var early: [Int64: Int64] = [:]
    private var time = 0.0
    private var playingSince = 0.0

    public init(size: Int64, bytesPerSecond: Double) {
        self.size = size
        self.bytesPerSecond = bytesPerSecond
    }

    /// What is ahead of the playhead without a gap, in seconds of playing.
    public var bufferedSeconds: Double { (Double(received) - playhead) / bytesPerSecond }

    // MARK: Time passing

    /// Plays up to `now`.
    public mutating func advance(to now: Double) {
        guard now > time else { return }
        defer { time = now }
        guard state == .playing else { return }
        let needed = (now - time) * bytesPerSecond
        let available = Double(received) - playhead
        if needed <= available {
            playhead += needed
            // Near the end of the file the buffer runs down without anything
            // being wrong.
            if now - playingSince >= Self.settleSeconds, received < size {
                smallestBuffer = min(smallestBuffer ?? .infinity, bufferedSeconds)
            }
        } else if received >= size {
            playhead = Double(size)
            state = .ended
        } else {
            playhead = Double(received)
            stalls += 1
            smallestBuffer = 0
            state = .stalled(since: time + available / bytesPerSecond)
        }
    }

    /// Bytes that were asked for with ``request(_:ahead:)`` have arrived.
    public mutating func received(_ range: Range<Int64>, at now: Double) {
        advance(to: now)
        guard range.lowerBound >= received, range.upperBound <= requested else { return }
        early[range.lowerBound] = range.upperBound
        while let end = early.removeValue(forKey: received) { received = end }
        guard bufferedSeconds >= Self.startSeconds || received >= size else { return }
        switch state {
        case .starting: startTime = now
        case .resuming(let since): resumeTime = now - since
        case .stalled(let since): stalledSeconds += max(now - since, 0)
        case .playing, .ended: return
        }
        state = .playing
        playingSince = now
    }

    /// Goes on from `position`, with nothing buffered there.
    public mutating func jump(to position: Int64, at now: Double) {
        advance(to: now)
        if case .stalled(let since) = state { stalledSeconds += max(now - since, 0) }
        state = .resuming(since: now)
        received = min(max(position, 0), size)
        requested = received
        playhead = Double(received)
        early.removeAll()
    }

    /// Ends the run, counting a stall that is still going on.
    public mutating func finish(at now: Double) {
        advance(to: now)
        guard case .stalled(let since) = state else { return }
        stalledSeconds += max(now - since, 0)
        state = .stalled(since: now)
    }

    // MARK: Asking for more

    /// The next `length` bytes to ask for, `nil` once `ahead` seconds beyond the
    /// playhead have been asked for.
    public mutating func request(_ length: Int, ahead: Double) -> Range<Int64>? {
        guard requested < size, Double(requested) < playhead + ahead * bytesPerSecond else { return nil }
        let range = requested..<min(requested + Int64(length), size)
        requested = range.upperBound
        return range
    }

    /// Whether playing reaches the start of `range` within `seconds`.
    public func isDue(_ range: Range<Int64>, within seconds: Double) -> Bool {
        Double(range.lowerBound) - playhead < seconds * bytesPerSecond
    }
}
