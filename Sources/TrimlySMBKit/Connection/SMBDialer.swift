import Foundation

/// Starts connects without blocking the thread that wants them.
///
/// `smb2_connect_share_async` looks the server's name up before it returns, and
/// nothing can interrupt `getaddrinfo`, which takes 30 s with a dead DNS server.
/// So that one call runs on a helper thread, while the caller goes on noticing
/// deadlines, cancellation and `close()`.
///
/// It is the whole call and not a lookup ahead of it, because the second lookup
/// is not reliably answered from a cache: a `.local` name with only an IPv4
/// address takes 5 s every time.
enum SMBDialer {
    /// Calls `finish` once with what libsmb2 returned: before this returns when
    /// there is nothing to look up, otherwise later, on the helper thread.
    ///
    /// Leave `context` alone until then. The helper keeps it alive, so a caller
    /// that no longer wants it just lets go, and the helper destroys it.
    static func dial(_ context: SMBContext, log: SMBLog, finish: @escaping @Sendable (Int32) -> Void) {
        guard context.login.needsLookup else { return finish(context.connect()) }
        let label = context.label
        // Safety: the caller does not touch the context until `finish` is called,
        // and this thread does not after that.
        nonisolated(unsafe) let context = context
        let thread = Thread {
            let started = SMBClock.now
            let status = context.connect()
            if status != 0 || SMBClock.now - started > 1 {
                log.log(.warning, "[SMB-DIAL] failed or slow conn=\(label) status=\(status) "
                    + "elapsedMs=\(SMBClock.milliseconds(since: started))")
            }
            finish(status)
        }
        thread.name = "TrimlySMBKit.dial"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}
