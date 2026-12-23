/// Which waiting read a connection sends next.
///
/// A player that is short of data always has another read waiting. Serving it
/// first without exception held up every other file until its reads had waited
/// for ``patience``, and again for each round of them: a thumbnail that needs
/// four rounds took up to 19.5 s on a tablet, against 5 to 9 s on a connection
/// of its own. So a reader that waits for its bytes may pass the player, within
/// a quarter of the link. With that the same thumbnails took 1.3 s at most,
/// against 7.1 s, for 4 % of the player's rate.
///
/// An export or a long analysis always has another read waiting, too. Batch
/// reads therefore have a share beside interactive ones in the same way: while
/// it lasts they count as interactive, and beyond it they come right after them.
/// The player's quarter is for both together.
struct SMBReadOrder {
    /// What has waited this long, in seconds, goes first whatever it is.
    static let patience = 3.0
    /// What interactive and batch reads together may send before a player's.
    private var besidePlayer = SMBReadShare(cost: 3)
    /// What batch reads may send as if they were interactive.
    private var besideInteractive = SMBReadShare(cost: 4)

    /// Lower goes first, and what has waited longer among equals. Without the
    /// shares, for choosing whom to connect for.
    static func rank(_ priority: SMBPriority, waited: Double) -> Int {
        if waited >= patience { return 0 }
        return switch priority {
        // 1 is for batch reads that pass a player, see below.
        case .playback: 2
        case .interactive: 3
        case .batch: 4
        case .readAhead: 5
        case .background: 6
        }
    }

    /// The rank for the next READ on this connection, or for the OPEN before it.
    /// An OPEN moves no data, so nobody has to pass that of a player.
    func rank(_ priority: SMBPriority, waited: Double, opens: Bool = false) -> Int {
        if opens, priority == .playback { return -1 }
        let counted = priority == .batch && besideInteractive.isLeft ? .interactive : priority
        guard waited < Self.patience, besidePlayer.isLeft else { return Self.rank(counted, waited: waited) }
        return switch counted {
        case .interactive: 0
        case .batch: 1
        case .playback, .readAhead, .background: Self.rank(counted, waited: waited)
        }
    }

    /// `waiting` is what could have been sent instead. A share costs something
    /// only while those it is taken from are waiting.
    mutating func sent(_ priority: SMBPriority, bytes: Int, beside waiting: Set<SMBPriority>) {
        if priority == .playback { return besidePlayer.earn(bytes) }
        if waiting.contains(.playback) { besidePlayer.spend(bytes) }
        if priority == .interactive { besideInteractive.earn(bytes) }
        if priority == .batch, waiting.contains(.interactive) { besideInteractive.spend(bytes) }
    }
}

/// Lets one kind of read go before another for a part of the bytes.
struct SMBReadShare {
    /// Bytes of the others for each byte of its own.
    let cost: Int
    /// Bytes of the others not yet used up. The limit keeps a long undisturbed
    /// stretch of theirs from earning more than about one block at once.
    private var balance: Int
    private var limit: Int { cost * SMBReadWindow.quantum }

    init(cost: Int) {
        self.cost = cost
        balance = cost * SMBReadWindow.quantum
    }

    var isLeft: Bool { balance > 0 }

    /// The others have sent `bytes`.
    mutating func earn(_ bytes: Int) { balance = min(balance + bytes, limit) }

    /// `bytes` have been sent while the others waited.
    mutating func spend(_ bytes: Int) { balance = max(balance - cost * bytes, -limit) }
}
