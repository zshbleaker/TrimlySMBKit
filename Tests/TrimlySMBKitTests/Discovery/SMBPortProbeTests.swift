import Network
import Testing
@testable import TrimlySMBKit

@Suite("The questions of the scan", .timeLimit(.minutes(2)))
struct SMBPortProbeTests {
    @Test("a port that takes a connection is reachable, a closed one is not")
    func reachability() async throws {
        let server = try LoopbackSocket(.tcp)
        #expect(await SMBPortProbe.reaches("127.0.0.1", port: server.port))
        let closed = try LoopbackSocket(.tcpNotListening)
        #expect(await SMBPortProbe.reaches("127.0.0.1", port: closed.port) == false)
    }

    @Test("a name counts only when it leads to the address it was found at")
    func forwardCheck() async throws {
        let server = try LoopbackSocket(.tcp)
        #expect(await SMBPortProbe.reaches("localhost", port: server.port, expecting: "127.0.0.1"))
        #expect(await SMBPortProbe.reaches("localhost", port: server.port, expecting: "127.0.0.2") == false)
    }

    /// A connection that never gets ready: nothing listens for the state.
    private func unanswered(within limit: Duration) async -> String {
        await SMBNetworkQuestion.ask(
            over: NWConnection(host: "127.0.0.1", port: 9, using: .udp),
            within: limit, otherwise: "nothing"
        ) { _, _ in }
    }

    @Test("a question without an answer ends at its limit")
    func limit() async {
        #expect(await unanswered(within: .milliseconds(50)) == "nothing")
    }

    @Test("cancelling a question ends it at once, also before it was asked")
    func cancellation() async {
        let start = ContinuousClock.now
        let task = Task { await unanswered(within: .seconds(600)) }
        task.cancel()
        #expect(await task.value == "nothing")
        let later = Task { await unanswered(within: .seconds(600)) }
        try? await Task.sleep(for: .milliseconds(50))
        later.cancel()
        #expect(await later.value == "nothing")
        #expect(ContinuousClock.now - start < .seconds(300))
    }
}
