/// How urgent a request is. A connection sends what is waiting in this order, but
/// lets ``interactive`` and ``batch`` reads go earlier for a part of the time, as
/// described below. A request that has waited for 3 seconds goes first, so nothing
/// waits for ever. The order holds on one connection; connections do not wait for
/// each other.
///
/// Choose by what happens when the answer comes late:
///
/// - Something that is playing stops: ``playback``. Use it only for what a player
///   needs very soon. Its later data is ``readAhead``, or the player holds up
///   everybody else without any gain.
/// - Somebody waits, for a thumbnail, an export, the header of a file:
///   ``interactive``.
/// - Somebody waits, but for one of many, such as a picture for each file of a
///   folder: ``batch``. While interactive reads wait too, batch reads together get
///   about a quarter of what those get, so that many of them do not hold up the
///   one thing a person is looking at.
/// - Nothing yet, because it is read in advance: ``readAhead``, or ``background``
///   when the work itself can wait.
///
/// While a player is short of data, interactive and batch reads together still get
/// about a quarter of the connection.
///
/// Higher priorities compare greater.
public enum SMBPriority: Hashable, Sendable, Comparable, CaseIterable {
    /// Read-ahead for work in the background, such as an analysis.
    case background
    /// Read-ahead that nobody is waiting for yet.
    case readAhead
    /// Somebody is waiting for one of many: a picture for each file of a folder,
    /// a check of each file that was added.
    case batch
    /// Somebody is waiting: a thumbnail, an export, a listing. The default.
    case interactive
    /// The picture stops without these bytes.
    case playback
}
