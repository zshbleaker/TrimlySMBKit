/// What one login sees of one share. Every connection serves one at a time.
struct SMBTree: Hashable, Sendable {
    let login: SMBLogin
    let share: String

    static func == (left: Self, right: Self) -> Bool {
        left.login === right.login && left.share == right.share
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(login.id)
        hasher.combine(share)
    }
}

/// What the choice of a connection for a read depends on.
struct SMBConnectionLoad {
    /// Those with requests on the connection, and the one it is connected for.
    var trees: Set<SMBTree>
    var lastRequest = 0.0

    /// The connection for a tree's next read, `nil` for a new one.
    ///
    /// A tree stays where it already is, so that all its files share one
    /// pipeline. Trees share a connection only when there may be no more, and
    /// then the one unused for longest among the least crowded, which belongs to
    /// a reader that has paused or is done.
    static func index(for tree: SMBTree, among loads: [SMBConnectionLoad], limit: Int) -> Int? {
        if let index = loads.firstIndex(where: { $0.trees.contains(tree) }) { return index }
        guard loads.count >= limit else { return nil }
        return loads.indices.min {
            (loads[$0].trees.count, loads[$0].lastRequest) < (loads[$1].trees.count, loads[$1].lastRequest)
        }
    }
}

/// How long a tree keeps a shared connection while another one waits for it.
///
/// Every handover costs a handshake: about six round trips on a local network,
/// and up to 15 s measured on an Apple TV. Handing over in each gap between two
/// reads, three shares on two connections took 81 logins for 120 reads.
struct SMBConnectionTurn {
    /// Longer than the gap between two sequential reads, short enough for a
    /// player that waits. Also the least a tree gets for its handshake.
    static let grace = 0.25

    private let began: Double
    private let limit: Double
    /// The last time the tree was reading, and reading for a player.
    private var worked: Double
    private var played = -Double.infinity
    private var isWorking = false
    private var isPlaying = false

    /// Four times the handshake keeps its part of the time small. The bounds
    /// leave a cheap one 2 s of reading, and after an expensive one still give
    /// several others their turn before their reads time out.
    init(began: Double, handshake: Double) {
        self.began = began
        worked = began
        limit = min(max(4 * handshake, 2), 8)
    }

    /// To be called whenever either may have changed: whether the tree has reads
    /// waiting or on their way, and whether one of them is for a player.
    mutating func update(at now: Double, isWorking: Bool, isPlaying: Bool) {
        // Until now it did what it did at the last call.
        if self.isWorking || isWorking { worked = now }
        if self.isPlaying || isPlaying { played = now }
        self.isWorking = isWorking
        self.isPlaying = isPlaying
    }

    /// When the turn ends if nothing changes before: at its limit, or once the
    /// tree has been silent for the grace. A player that waits also cuts other
    /// work short, but not a tree that is serving a player itself.
    func end(playerWaits: Bool) -> Double {
        var end = began + limit
        if !isWorking { end = min(end, worked + Self.grace) }
        if playerWaits, !isPlaying { end = min(end, max(began, played) + Self.grace) }
        return end
    }
}
