import Foundation
import Synchronization

/// Memory that READs fill in place and that is handed out without a copy. It is
/// freed with the last reference, so whoever gives it to libsmb2 keeps one until
/// libsmb2 is done with it.
///
/// Safety: each byte is written by one READ at a time, on the thread of the
/// connection, and read by nobody until all are written: ``SMBRead`` makes
/// `data` only after the last answer, and the answer passes through a lock.
private final class SMBReadBuffer: @unchecked Sendable {
    let start: UnsafeMutableRawPointer
    let count: Int

    init?(count: Int) {
        guard let start = malloc(max(count, 1)) else { return nil }
        self.start = start
        self.count = count
    }

    deinit { free(start) }

    var data: Data {
        guard count > 0 else { return Data() }
        return Data(bytesNoCopy: start, count: count, deallocator: .custom { _, _ in withExtendedLifetime(self) {} })
    }
}

/// One range that somebody waits for, as a whole.
///
/// It is made by the caller, worked off by the thread of one connection, and
/// ends once: with all of its bytes, or with an error, which can come while
/// READs into its memory are still on their way.
final class SMBRead: Sendable {
    let file: SMBMediaFile
    /// Asked for whenever it matters: it can change while the read waits.
    private let currentPriority: @Sendable () -> SMBPriority
    /// A connect that runs out of time ends the read, instead of being tried
    /// once more.
    let waitsForOneConnect: Bool
    /// An empty range only prepares the file.
    let range: Range<Int64>
    private let buffer: SMBReadBuffer
    /// Bytes that have not arrived.
    private let missing: Atomic<Int>
    private let answer = SMBAnswer<Data>()
    /// Of the connection that has the read.
    private let wakeup = Mutex<SMBWakeup?>(nil)

    convenience init(_ range: Range<Int64>, of file: SMBMediaFile, priority: SMBPriority) throws(SMBError) {
        try self.init(range, of: file, waitsForOneConnect: false) { priority }
    }

    init(
        _ range: Range<Int64>, of file: SMBMediaFile, waitsForOneConnect: Bool,
        priority: @escaping @Sendable () -> SMBPriority
    ) throws(SMBError) {
        guard let count = Int(exactly: range.count), let buffer = SMBReadBuffer(count: count) else {
            throw SMBError(.failed, posixCode: ENOMEM)
        }
        self.file = file
        self.waitsForOneConnect = waitsForOneConnect
        currentPriority = priority
        self.range = range
        self.buffer = buffer
        missing = Atomic(count)
    }

    // MARK: For the caller

    /// Waits for all bytes. To be read once. Cancelling the task ends the read.
    var data: Data {
        get async throws(SMBError) {
            let result = await withTaskCancellationHandler { await answer.result } onCancel: { cancel() }
            return try result.get()
        }
    }

    /// Lets go of the caller at once. What is still waiting is not sent any more.
    func cancel() {
        guard answer.give(.failure(SMBError(.cancelled))) else { return }
        wakeup.withLock { $0 }?.signal()
    }

    // MARK: For the connection

    var priority: SMBPriority { currentPriority() }

    /// Says whom to wake when nobody wants the read any more.
    func assign(to wakeup: SMBWakeup) {
        self.wakeup.withLock { $0 = wakeup }
    }

    /// Whether the caller has its answer, so that nothing more needs to be sent.
    var isFinished: Bool { answer.isGiven }

    /// Where the byte at `offset` of the file goes.
    func destination(of offset: Int64) -> UnsafeMutablePointer<UInt8> {
        (buffer.start + Int(offset - range.lowerBound)).assumingMemoryBound(to: UInt8.self)
    }

    /// `count` more bytes are in their place, and libsmb2 is done with them.
    func arrived(_ count: Int) {
        guard missing.subtract(count, ordering: .acquiringAndReleasing).newValue == 0 else { return }
        answer.give(.success(buffer.data))
    }

    /// Ends the read. That a file has been closed, or replaced on the server,
    /// explains whatever happens to its reads.
    func fail(_ error: SMBError) {
        answer.give(.failure(file.isClosed ? SMBError(.closed) : file.hasChanged ? SMBError(.fileChanged) : error))
    }
}

/// A part of a read that waits to be sent, or is on its way.
struct SMBBlock {
    let read: SMBRead
    private(set) var offset: Int64
    private(set) var count: Int
    /// Since when it has waited for its turn.
    private(set) var queued: Double
    /// It has been lost once. The next time ends the read.
    var isRetry = false
    /// All of it has been asked for before.
    private var wasSent = false

    /// All of a read. It is cut when it is sent, not before.
    init(_ read: SMBRead, at now: Double) {
        self.read = read
        offset = read.range.lowerBound
        count = read.range.count
        queued = now
    }

    var file: SMBMediaFile { read.file }
    var tree: SMBTree { read.file.tree }
    var priority: SMBPriority { read.priority }

    /// Takes the first `size` bytes off. What remains is a new block, which
    /// starts to wait now, behind everybody of its priority. That way large
    /// reads take turns, and a small one does not wait for all of a large one.
    ///
    /// What was lost on its way and is sent again in parts has one retry for all
    /// of them. What has only waited for a connection has one for each block.
    mutating func removeFirst(_ size: Int, at now: Double) -> SMBBlock {
        var first = self
        first.count = size
        offset += Int64(size)
        count -= size
        queued = now
        if !wasSent { isRetry = false }
        first.wasSent = true
        return first
    }
}
