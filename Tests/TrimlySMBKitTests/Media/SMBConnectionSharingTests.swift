import Testing
@testable import TrimlySMBKit

@Suite("Which connection a read goes to")
struct SMBConnectionLoadTests {
    private let trees: [SMBTree] = {
        let login = SMBLogin.test()
        return (0..<6).map { SMBTree(login: login, share: "share\($0)") }
    }()

    private func load(_ trees: SMBTree..., lastRequest: Double = 0) -> SMBConnectionLoad {
        SMBConnectionLoad(trees: Set(trees), lastRequest: lastRequest)
    }

    @Test("each share gets a connection of its own up to the limit")
    func ownConnections() {
        var loads: [SMBConnectionLoad] = []
        for tree in trees.prefix(4) {
            #expect(SMBConnectionLoad.index(for: tree, among: loads, limit: 4) == nil)
            loads.append(load(tree))
        }
        #expect(SMBConnectionLoad.index(for: trees[4], among: loads, limit: 4) != nil)
        #expect(SMBConnectionLoad.index(for: trees[4], among: loads, limit: 5) == nil)
    }

    @Test("a share stays where it is")
    func staying() {
        let loads = [load(trees[0], trees[1]), load(trees[2])]
        #expect(SMBConnectionLoad.index(for: trees[1], among: loads, limit: 4) == 0)
        #expect(SMBConnectionLoad.index(for: trees[2], among: loads, limit: 1) == 1)
    }

    /// Equal in everything but identity.
    @Test("the same share for another login is another one")
    func otherLogin() {
        let other = SMBTree(login: .test(), share: trees[0].share)
        #expect(other != trees[0])
        #expect(SMBConnectionLoad.index(for: other, among: [load(trees[0])], limit: 4) == nil)
    }

    @Test("at the limit the connection unused for longest is shared")
    func longestIdle() {
        let loads = [
            load(trees[0], lastRequest: 40), load(trees[1], lastRequest: 10),
            load(trees[2], lastRequest: 30), load(trees[3], lastRequest: 20),
        ]
        #expect(SMBConnectionLoad.index(for: trees[4], among: loads, limit: 4) == 1)
    }

    @Test("a connection that is already shared is avoided")
    func leastCrowded() {
        let loads = [
            load(trees[0], trees[4], lastRequest: 10), load(trees[1], lastRequest: 20),
            load(trees[2], lastRequest: 40), load(trees[3], lastRequest: 30),
        ]
        #expect(SMBConnectionLoad.index(for: trees[5], among: loads, limit: 4) == 1)
    }
}

@Suite("Turns on a shared connection")
struct SMBConnectionTurnTests {
    /// Reads until `silent`, for a player until `unplayed`.
    private func turn(handshake: Double = 0.1, silent: Double? = nil, unplayed: Double? = nil) -> SMBConnectionTurn {
        var turn = SMBConnectionTurn(began: 100, handshake: handshake)
        turn.update(at: 100, isWorking: true, isPlaying: unplayed != nil)
        if let unplayed { turn.update(at: unplayed, isWorking: true, isPlaying: false) }
        if let silent { turn.update(at: silent, isWorking: false, isPlaying: false) }
        return turn
    }

    /// Without it a share lost its connection in the gap between two reads. The
    /// read may have taken any time, with nothing to look at in between.
    @Test("the grace counts from the last answer, not from the last request")
    func grace() {
        #expect(turn(silent: 101.5).end(playerWaits: false) == 101.75)
        #expect(turn(silent: 101.5).end(playerWaits: true) == 100.25)
    }

    @Test("the next read in time ends the silence")
    func gap() {
        var turn = turn(silent: 100.5)
        turn.update(at: 100.6, isWorking: true, isPlaying: false)
        #expect(turn.end(playerWaits: false) == 102)
    }

    @Test("a busy share gives way at the limit")
    func limit() {
        #expect(turn().end(playerWaits: false) == 102)
        #expect(turn(unplayed: 150).end(playerWaits: true) == 102)
    }

    @Test("an expensive handshake buys a longer turn, within bounds", arguments: [(0, 2), (1, 4), (15, 8)])
    func handshake(seconds: Double, limit: Double) {
        #expect(turn(handshake: seconds).end(playerWaits: false) == 100 + limit)
    }

    @Test("a player that waits cuts other work short")
    func playerWaits() {
        #expect(turn(handshake: 15).end(playerWaits: true) == 100.25)
    }

    @Test("a player that waits does not cut another player short")
    func twoPlayers() {
        var playing = SMBConnectionTurn(began: 100, handshake: 1)
        playing.update(at: 100, isWorking: true, isPlaying: true)
        #expect(playing.end(playerWaits: true) == 104)
        #expect(turn(handshake: 1, unplayed: 101).end(playerWaits: true) == 101.25)
    }
}
