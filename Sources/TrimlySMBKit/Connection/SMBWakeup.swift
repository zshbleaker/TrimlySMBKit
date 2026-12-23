import Darwin
import Synchronization

/// Ends another thread's `poll`.
///
/// The thread that waits puts ``descriptor`` among those it polls and repeats
/// three steps in this order: ``clear()``, look at everything that `signal()`
/// may announce, wait. Whoever has news stores it first and signals then. News
/// that comes after the look ends the wait at once, so none is missed.
///
/// Signals are not counted: any number of them before a `clear()` is one. Both
/// ends of the pipe close with the last reference, so signalling is safe for as
/// long as one can, whether or not anyone still waits.
final class SMBWakeup: Sendable {
    /// Readable from `signal()` until `clear()`.
    let descriptor: Int32
    private let writeEnd: Int32
    /// Whether the pipe holds a byte. It never holds more, so neither writing
    /// nor reading can block.
    private let signalled = Mutex(false)

    /// Fails when the process has no descriptors left.
    init() throws(SMBError) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw SMBError(.failed, posixCode: errno) }
        descriptor = ends[0]
        writeEnd = ends[1]
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    }

    deinit {
        close(descriptor)
        close(writeEnd)
    }

    func signal() {
        signalled.withLock { signalled in
            guard !signalled else { return }
            var byte: UInt8 = 1
            signalled = write(writeEnd, &byte, 1) == 1
        }
    }

    func clear() {
        signalled.withLock { signalled in
            guard signalled else { return }
            var byte: UInt8 = 0
            signalled = read(descriptor, &byte, 1) != 1
        }
    }

    /// Waits for a signal alone, for a thread that has no socket to poll.
    /// Returns whether there is one. It can also return early without.
    @discardableResult
    func wait(until deadline: Double) -> Bool {
        var end = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&end, 1, SMBClock.pollTimeout(until: deadline)) > 0
    }
}
