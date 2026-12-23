/// Which waiting read a connection sends next.
///
/// A player that is short of data always has another read waiting. Serving it
/// first without exception held up every other file until its reads had waited
/// for ``patience``, and again for each round of them: a thumbnail that needs
/// four rounds took up to 19.5 s on a tablet, against 5 to 9 s on a connection
/// of its own. So a reader that waits for its bytes may pass the player, within
/// a quarter of the link. With that the same thumbnails took 1.3 s at most,
/// against 7.1 s, for 4 % of the player's rate.
struct SMBReadOrder {
    /// Player bytes for each byte of a reader that passed it.
    static let playerShare = 3
    /// What has waited this long, in seconds, goes first whatever it is.
    static let patience = 3.0
    private static let limit = playerShare * SMBReadWindow.quantum
    /// Player bytes not yet used to let a reader pass. The limit keeps a long
    /// undisturbed stretch from earning more than about one block at once.
    private var balance = limit

    /// Lower goes first, and what has waited longer among equals. Without the
    /// shares, for choosing whom to connect for.
    static func rank(_ priority: SMBPriority, waited: Double) -> Int {
        if waited >= patience { return 0 }
        return switch priority {
        case .playback: 1
        case .interactive: 2
        case .readAhead: 3
        case .background: 4
        }
    }

    /// The rank for the next READ on this connection, or for the OPEN before it.
    /// An OPEN moves no data, so nobody has to pass that of a player.
    func rank(_ priority: SMBPriority, waited: Double, opens: Bool = false) -> Int {
        if opens, priority == .playback { return -1 }
        return priority == .interactive && balance > 0 ? 0 : Self.rank(priority, waited: waited)
    }

    /// Passing costs a reader its bytes only while a player is waiting.
    mutating func sent(_ priority: SMBPriority, bytes: Int, playerWaits: Bool) {
        if priority == .playback {
            balance = min(balance + bytes, Self.limit)
        } else if playerWaits {
            balance = max(balance - Self.playerShare * bytes, -Self.limit)
        }
    }
}
