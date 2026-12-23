/// Everything that must happen on a connection at a certain time, in seconds of
/// ``SMBClock``. `.infinity` is never.
///
/// The thread sleeps until the ``nearest`` and does not look in between, and
/// what is due is decided by the same values. So each deadline has to be here:
/// one that is not, is never kept.
struct SMBDeadlines {
    /// The server has to have answered the oldest open request, or be connected.
    var answer = Double.infinity
    /// A read has waited for too long on a connection that delivers nothing.
    var read = Double.infinity
    /// The connection goes to somebody else.
    var turn = Double.infinity
    /// A connection that nobody uses ends.
    var idle = Double.infinity

    var nearest: Double { min(answer, read, turn, idle) }
}
