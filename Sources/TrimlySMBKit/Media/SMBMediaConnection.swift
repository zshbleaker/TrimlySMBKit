import Foundation
import Synchronization

/// The thread that reads files over one connection, and its mailbox.
///
/// Commands are posted from anywhere. The thread takes them, lets its
/// ``SMBMediaDriver`` do all that can be done, and sleeps in `poll` until there
/// is an answer, another command or a deadline. The driver lives and dies on the
/// thread.
///
/// The thread keeps this object and not the pool, so that a pool nobody uses any
/// more can go away. That ends its threads.
final class SMBMediaConnection: Sendable {
    /// Names the thread, also in the log.
    let label = String(UUID().uuidString.prefix(4))
    let wakeup: SMBWakeup

    private struct Mailbox {
        var commands: [SMBMediaDriver.Command] = []
        var isEnded = false
    }
    private let mailbox = Mutex(Mailbox())

    /// Fails when the process has no descriptors left.
    init() throws(SMBError) {
        wakeup = try SMBWakeup()
    }

    // MARK: For the pool

    /// Puts a command into the mailbox. Call ``wake()`` afterwards.
    func post(_ command: SMBMediaDriver.Command) {
        mailbox.withLock { $0.commands.append(command) }
    }

    /// Hands a read over. Call ``wake()`` afterwards.
    func post(_ read: SMBRead) {
        read.assign(to: wakeup)
        post(.read(read))
    }

    func wake() { wakeup.signal() }

    /// Ends the thread at once, whatever it is doing.
    func end() {
        mailbox.withLock { $0.isEnded = true }
        wake()
    }

    var hasMail: Bool { mailbox.withLock { !$0.commands.isEmpty } }

    /// Starts the thread, which leaves when the pool lets it go or is gone.
    func start(for pool: SMBConnectionPool) {
        let (idleTimeout, log) = (pool.idleTimeout, pool.log)
        let thread = Thread { [weak pool] in
            self.run(idleTimeout: idleTimeout, log: log) { pool?.settle(self, for: $0) ?? false }
        }
        thread.name = "TrimlySMBKit.media.\(label)"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    // MARK: The thread

    /// `settle` is asked whenever nothing is going on, with whom the connection
    /// is for, and returns whether to stay.
    private func run(idleTimeout: Duration, log: SMBLog, settle: (SMBTree?) -> Bool) {
        let driver = SMBMediaDriver(label: label, idleTimeout: idleTimeout, log: log) { context in
            SMBDialer.dial(context, log: log) { status in
                self.post(.dialled(status))
                self.wake()
            }
        }
        while true {
            // In this order, see `SMBWakeup`: what comes after the mailbox was
            // emptied ends the wait.
            wakeup.clear()
            guard let commands = takeMail() else { break }
            driver.step(commands)
            if !driver.isBusy, !settle(driver.boundTree) { break }
            driver.wait(or: wakeup)
        }
        driver.end()
    }

    /// `nil` when the thread has to end.
    private func takeMail() -> [SMBMediaDriver.Command]? {
        mailbox.withLock { mailbox in
            defer { mailbox.commands.removeAll() }
            return mailbox.isEnded ? nil : mailbox.commands
        }
    }
}
