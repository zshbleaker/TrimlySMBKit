import Testing
@testable import TrimlySMBKit

@Suite("Reads on a lost connection")
struct SMBReadRetryTests {
    private func fate(
        _ code: SMBError.Code, _ stage: SMBReadRetry.Stage, isRetry: Bool = false
    ) -> SMBReadRetry.Fate {
        SMBReadRetry.fate(after: SMBError(code), stage: stage, isRetry: isRetry)
    }

    @Test("only what had been sent spends its retry")
    func sent() {
        #expect(fate(.connectionLost, .sent) == .retry)
        #expect(fate(.timedOut, .sent) == .retry)
        #expect(fate(.connectionLost, .sent, isRetry: true) == .fail)
        #expect(fate(.connectionLost, .queued) == .keep)
        #expect(fate(.timedOut, .queued, isRetry: true) == .keep)
    }

    /// Nobody waits out the read timeout on a server that refuses to connect.
    @Test("a second failed connect ends everybody who waits")
    func secondConnect() {
        #expect(fate(.unreachable, .connecting) == .retry)
        #expect(fate(.timedOut, .connecting) == .retry)
        #expect(fate(.unreachable, .connecting, isRetry: true) == .fail)
    }

    /// But a port that refuses at once, or a dead connection, is tried again.
    @Test("a caller that waits for one connect does not wait for two")
    func onlyConnect() {
        #expect(fate(.timedOut, .connectingOnce) == .fail)
        #expect(fate(.unreachable, .connectingOnce) == .retry)
        #expect(fate(.connectionLost, .connectingOnce) == .retry)
        #expect(fate(.unreachable, .connectingOnce, isRetry: true) == .fail)
    }

    @Test("a refusal is final at every stage", arguments: [
        SMBReadRetry.Stage.queued, .connecting, .connectingOnce, .sent,
    ])
    func refusal(stage: SMBReadRetry.Stage) {
        #expect(fate(.authenticationFailed, stage) == .fail)
        #expect(fate(.shareUnavailable, stage) == .fail)
        #expect(fate(.notFound, stage) == .fail)
    }

    @Test("a READ that others have overtaken gets both attempts on one connection")
    func overtaken() {
        // Nothing that was sent later has been answered: the link may be dead.
        #expect(SMBReadRetry.patience(8, overtakenBy: -.infinity, isRetry: false) == 8)
        #expect(SMBReadRetry.patience(8, overtakenBy: -1, isRetry: false) == 8)
        // Replies a little out of order are normal on a slow link.
        #expect(SMBReadRetry.patience(8, overtakenBy: 0.5, isRetry: false) == 8)
        #expect(SMBReadRetry.patience(8, overtakenBy: 7, isRetry: false) == 16)
        // It has no second attempt to wait for.
        #expect(SMBReadRetry.patience(8, overtakenBy: 7, isRetry: true) == 8)
    }
}
