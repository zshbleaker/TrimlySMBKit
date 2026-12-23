/// How much one READ asks for: a whole block, or less on a link so slow that a
/// block would not arrive within the time for one request.
///
/// libsmb2 reports a READ when all of it is there. One that comes in steadily and
/// one that hangs look the same until then, and the bytes of other files say
/// nothing about it, so the time for a request is not extended. Instead a slow
/// link gets READs that fit into it. In the usual 8 s, a block of 256 KiB needs
/// 32 KB/s, two READs of 64 KiB need 16. Two, and of different files, because one
/// that hangs would otherwise keep the link from everybody else.
///
/// Whether a link is slow shows when a block runs out of time, or before that
/// when a READ that had the link to itself took as long as would be too long for
/// a block. That can also be a disk that had to spin up. It costs two small READs,
/// whose answers prove the link fast again.
struct SMBReadSize {
    /// What one unit of credit pays for, so that smaller ones save nothing.
    static let small = 64 << 10

    /// READs are small, and no more than two of them are on their way, one for
    /// each file.
    private(set) var isReduced = false

    /// The most that one READ may ask for.
    var limit: Int { isReduced ? Self.small : SMBReadWindow.quantum }

    /// Whether a READ of `count` bytes may join those that ask for `sent` bytes
    /// and are on their way. On a slow link it would wait behind them for part of
    /// its own time.
    func admits(_ count: Int, beside sent: Int) -> Bool {
        !isReduced || sent + count <= 2 * Self.small
    }

    /// Whether a file may ask for more while `sent` bytes for it are on their way,
    /// which are only counted on a slow link.
    func admitsFile(with sent: @autoclosure () -> Int) -> Bool {
        !isReduced || sent() < Self.small
    }

    /// A READ for `count` bytes was not answered in time. If it was small, its
    /// size was not the reason.
    mutating func expired(_ count: Int) {
        if count > Self.small { isReduced = true }
    }

    /// A READ brought `count` bytes after `seconds`, on a connection that allows
    /// `timeout` for each. `alone`: no other was out when it was sent. Otherwise
    /// it has waited behind the bytes of others, which can prove a link fast, but
    /// not slow.
    ///
    /// The way back takes a clear margin: two blocks may be on their way when the
    /// rate is not known yet, and the second one has to arrive in time as well.
    mutating func answered(after seconds: Double, count: Int, alone: Bool, timeout: Double) {
        guard count > 0 else { return }
        let block = seconds * Double(SMBReadWindow.quantum) / Double(count)
        if block <= timeout / 4 {
            isReduced = false
        } else if alone, block > timeout, count >= Self.small { // less is mostly round trip
            isReduced = true
        }
    }
}
