import Testing
@testable import TrimlySMBKit

@Suite("Read order")
struct SMBReadOrderTests {
    private let block = SMBReadWindow.quantum

    /// Sends `count` blocks from queues that never run dry and returns whose. Of
    /// equal ranks the one goes first that has waited longest, as in the driver.
    /// It all takes no time, so nobody runs out of patience.
    private func send(_ count: Int, from queues: [SMBPriority], _ order: inout SMBReadOrder) -> [SMBPriority] {
        var queued = Array(queues.indices)
        return (0..<count).map { round in
            let next = queues.indices.min {
                (order.rank(queues[$0], waited: 0), queued[$0]) < (order.rank(queues[$1], waited: 0), queued[$1])
            } ?? 0
            queued[next] = queues.count + round
            order.sent(queues[next], bytes: block, beside: Set(queues))
            return queues[next]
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
            order.sent(.interactive, bytes: 16 << 10, beside: [.interactive, .playback])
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

    // MARK: Batch reads

    @Test("batch reads together get a quarter of what an interactive reader gets", arguments: [1, 8])
    func batchBesideInteractive(readers: Int) {
        var order = SMBReadOrder()
        let sent = send(100, from: [.interactive] + Array(repeating: .batch, count: readers), &order)
        #expect((19...21).contains(sent.count { $0 == .batch }))
        #expect(sent.prefix(2).contains(.batch), "a first read does not wait for its share")
    }

    @Test("beside a player, both together keep a quarter and share it in the same way")
    func batchBesidePlayerAndInteractive() {
        var order = SMBReadOrder()
        let sent = send(400, from: [.playback, .interactive, .batch], &order)
        #expect((298...302).contains(sent.count { $0 == .playback }))
        #expect((19...21).contains(sent.count { $0 == .batch }))
    }

    @Test("beside a player alone, batch reads get what interactive ones would")
    func batchBesidePlayer() {
        var (order, reference) = (SMBReadOrder(), SMBReadOrder())
        let sent = send(40, from: [.playback, .batch], &order)
        let expected = send(40, from: [.playback, .interactive], &reference)
        #expect(sent.map { $0 == .playback } == expected.map { $0 == .playback })
    }

    @Test("a batch read without a share passes a player, but no interactive read")
    func batchWithoutShare() {
        var order = SMBReadOrder()
        order.sent(.batch, bytes: block, beside: [.batch, .interactive])
        #expect(order.rank(.interactive, waited: 0) < order.rank(.batch, waited: 0))
        #expect(order.rank(.batch, waited: 0) < order.rank(.playback, waited: 0))
        #expect(order.rank(.batch, waited: 3) == order.rank(.interactive, waited: 3))
        #expect(order.rank(.batch, waited: 3) <= order.rank(.interactive, waited: 0), "waits for ever")
    }

    @Test("a long stretch of interactive reads earns batch reads no burst")
    func batchBurst() {
        var order = SMBReadOrder()
        _ = send(400, from: [.interactive], &order)
        #expect(send(8, from: [.interactive, .batch], &order).count { $0 == .batch } <= 2)
    }

    @Test("batch reads on their own run up no debt")
    func batchDebt() {
        var order = SMBReadOrder()
        _ = send(400, from: [.batch], &order)
        #expect(send(5, from: [.interactive, .batch], &order).contains(.batch))
        _ = send(400, from: [.playback, .batch], &order)
        #expect(send(5, from: [.interactive, .batch], &order).contains(.batch))
    }

    @Test("read-ahead waits for batch reads, too", arguments: [SMBPriority.readAhead, .background])
    func batchBeforeReadAhead(priority: SMBPriority) {
        var order = SMBReadOrder()
        #expect(send(40, from: [priority, .batch], &order).allSatisfy { $0 == .batch })
        #expect(send(40, from: [priority, .batch, .interactive], &order).allSatisfy { $0 != priority })
    }

    /// The order from before there were batch reads.
    @Test("without batch reads, the order is that of a player and its readers")
    func withoutBatch() {
        var order = SMBReadOrder()
        let sent = send(24, from: [.playback, .interactive, .interactive, .readAhead], &order)
        #expect(sent.map { $0 == .playback ? "P" : $0 == .interactive ? "I" : "-" }.joined() == "IPIPPPIPPPIPPPIPPPIPPPIP")
    }

    /// Whom to connect for next is not a matter of shares.
    @Test("without shares, priorities go one by one")
    func plainRanks() {
        let ranks = SMBPriority.allCases.sorted(by: >).map { SMBReadOrder.rank($0, waited: 0) }
        #expect(ranks == ranks.sorted() && Set(ranks).count == ranks.count)
    }
}
