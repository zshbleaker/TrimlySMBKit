/// How urgent a request is. A connection sends what is waiting in this order, but
/// lets ``interactive`` reads pass a player for a part of the time, as described
/// below. A request that has waited for 3 seconds goes first, so nothing waits
/// for ever. The order holds on one connection; connections do not wait for each
/// other.
///
/// Choose by what happens when the answer comes late:
///
/// - Something that is playing stops: ``playback``. Use it only for what a player
///   needs very soon. Its later data is ``readAhead``, or the player holds up
///   everybody else without any gain.
/// - Somebody waits, for a thumbnail, an export, the header of a file:
///   ``interactive``. While a player is short of data, these reads together still
///   get about a quarter of the connection.
/// - Nothing yet, because it is read in advance: ``readAhead``, or ``background``
///   when the work itself can wait.
///
/// Higher priorities compare greater.
public enum SMBPriority: Hashable, Sendable, Comparable, CaseIterable {
    /// Read-ahead for work in the background, such as an analysis.
    case background
    /// Read-ahead that nobody is waiting for yet.
    case readAhead
    /// Somebody is waiting: a thumbnail, an export, a listing. The default.
    case interactive
    /// The picture stops without these bytes.
    case playback
}
