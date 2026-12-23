import Foundation
import Synchronization

/// What the reading side knows about an open file. Outlives its ``SMBFile``
/// while reads that nobody waits for any more are finished.
final class SMBMediaFile: Sendable {
    /// Not the address of this object, which the next file may get while this
    /// one's handle is still open.
    let id = UUID()
    let tree: SMBTree
    let path: SMBPath
    private let first = Mutex<SMBItem?>(nil)
    private let changed = Atomic(false)
    private let closed = Atomic(false)
    private let window = Atomic(SMBReadWindow.quantum)

    init(_ path: SMBPath, login: SMBLogin) {
        tree = SMBTree(login: login, share: path.share)
        self.path = path
    }

    /// What the server said about the file when it was first opened, `nil` before
    /// that. This is the version that all bytes have to come from.
    var item: SMBItem? { first.withLock { $0 } }

    /// The path led to another version when it was opened again. Never reset: a
    /// reader that has seen bytes of the old one must not get any of the new one,
    /// nor go on if the old one comes back.
    var hasChanged: Bool { changed.load(ordering: .acquiring) }

    /// To be asked whenever the server has opened the file, with what it said,
    /// before anything is read through the new handle.
    func isStillTheSame(as opened: SMBItem) -> Bool {
        let isSame = first.withLock { first in
            guard let known = first else {
                first = opened
                return true
            }
            return known.isSameVersion(as: opened)
        }
        if !isSame { changed.store(true, ordering: .releasing) }
        return isSame
    }

    /// Names the file in the log.
    var label: String { String(id.uuidString.prefix(8)) }

    /// Never reset, like ``SMBLogin/isClosed``.
    var isClosed: Bool { closed.load(ordering: .acquiring) || tree.login.isClosed }

    /// Returns whether it was open.
    func close() -> Bool { !closed.exchange(true, ordering: .acquiringAndReleasing) }

    /// The window of the connection as of the latest answer to this file.
    var readWindow: Int {
        get { window.load(ordering: .relaxed) }
        set { window.store(newValue, ordering: .relaxed) }
    }
}

extension SMBItem {
    /// Whether nothing says that this is another file or that it was written to.
    /// It is no proof: a file can be replaced by one of the same size and date.
    ///
    /// The creation date is left out. A server whose file system has none may
    /// derive it from the other dates, so it can change by itself.
    func isSameVersion(as other: SMBItem) -> Bool {
        guard kind == other.kind, size == other.size else { return false }
        guard let modificationDate, let otherDate = other.modificationDate else { return true }
        return modificationDate == otherDate
    }
}
