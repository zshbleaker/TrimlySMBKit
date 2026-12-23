import Testing
@testable import TrimlySMBKit

@Suite("Read order")
struct SMBReadOrderTests {
    private let block = SMBReadWindow.quantum

    /// Sends `count` blocks from queues that never run dry and returns whose.
    private func send(_ count: Int, from queues: [SMBPriority], _ order: inout SMBReadOrder) -> [SMBPriority] {
        (0..<count).map { _ in
            let next = queues.min { order.rank($0, waited: 0) < order.rank($1, waited: 0) } ?? queues[0]
            order.sent(next, bytes: block, playerWaits: queues.contains(.playback))
            return next
        }
    }

    @Test("a reader gets a quarter beside a player that is short of data")
    func quarter() {
        var order = SMBReadOrder()
        let sent = send(40, from: [.playback, .interactive], &order)
        #expect((9...11).contains(sent.count { $0 == .interactive }))
        #expect(sent.prefix(2).contains(.interactive), "a first read does not wait for its share")
    }

    /// An undisturbed player must not save up a burst for whoever comes next.
    @Test("a long stretch of playback earns no burst")
    func burst() {
        var order = SMBReadOrder()
        _ = send(400, from: [.playback], &order)
        #expect(send(8, from: [.playback, .interactive], &order).count { $0 == .interactive } <= 3)
    }

    @Test("reading without a player runs up no debt")
    func debt() {
        var order = SMBReadOrder()
        _ = send(400, from: [.interactive], &order)
        #expect(send(4, from: [.playback, .interactive], &order).contains(.interactive))
    }

    @Test("small reads pay only for their bytes")
    func smallReads() {
        var order = SMBReadOrder()
        for _ in 0..<8 {
            #expect(order.rank(.interactive, waited: 0) < order.rank(.playback, waited: 0))
            order.sent(.interactive, bytes: 16 << 10, playerWaits: true)
        }
    }

    /// Shares are about bytes, and an OPEN moves none. Any number of pictures
    /// that are being opened would otherwise go before the film.
    @Test("nobody passes what a player opens")
    func opening() {
        let order = SMBReadOrder()
        let player = order.rank(.playback, waited: 0, opens: true)
        #expect(player < order.rank(.interactive, waited: 0, opens: true))
        #expect(player < order.rank(.background, waited: 3, opens: true))
        #expect(order.rank(.interactive, waited: 0, opens: true) == order.rank(.interactive, waited: 0))
        #expect(order.rank(.background, waited: 0, opens: true) == order.rank(.background, waited: 0))
    }

    @Test("read-ahead waits for the player, but not for ever", arguments: [SMBPriority.readAhead, .background])
    func readAhead(priority: SMBPriority) {
        var order = SMBReadOrder()
        #expect(send(40, from: [.playback, priority], &order).allSatisfy { $0 == .playback })
        #expect(order.rank(priority, waited: 3) < order.rank(.playback, waited: 0))
    }

    /// Whom to connect for next is not a matter of shares.
    @Test("without shares, priorities go one by one")
    func plainRanks() {
        let ranks = SMBPriority.allCases.sorted(by: >).map { SMBReadOrder.rank($0, waited: 0) }
        #expect(ranks == ranks.sorted() && Set(ranks).count == ranks.count)
    }
}
