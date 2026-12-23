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
    private let description = Mutex<SMBItem?>(nil)
    private let closed = Atomic(false)
    private let window = Atomic(SMBReadWindow.quantum)

    init(_ path: SMBPath, login: SMBLogin) {
        tree = SMBTree(login: login, share: path.share)
        self.path = path
    }

    /// What the server said about the file when it was last opened, `nil` before
    /// that.
    var item: SMBItem? {
        get { description.withLock { $0 } }
        set { description.withLock { $0 = newValue } }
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
