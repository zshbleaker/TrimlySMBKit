import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("SMB connection", .timeLimit(.minutes(1)), .needsFakeServer)
struct SMBContextTests {
    /// Drives a context until it is connected and returns how many passes it took.
    @discardableResult
    private func connect(_ context: SMBContext, _ wakeup: SMBWakeup) throws -> Int {
        let deadline = SMBClock.now + 20
        try #require(context.connect() == 0)
        var passes = 0
        while context.connected.status == nil {
            try #require(SMBClock.now < deadline, "no connection")
            wakeup.clear()
            try context.service(until: deadline, or: wakeup)
            passes += 1
        }
        try #require(context.connectError == nil)
        return passes
    }

    /// A periodic look would return in between.
    @Test("a pass with nothing to do lasts until its deadline")
    func noTick() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let context = try SMBContext(.test(port: server.port), share: "share")
        let wakeup = try SMBWakeup()
        try connect(context, wakeup)
        let deadline = SMBClock.now + 0.5
        try context.service(until: deadline, or: wakeup)
        #expect(SMBClock.now >= deadline)
    }

    @Test("a signal ends a pass long before its deadline")
    func wakeup() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let context = try SMBContext(.test(port: server.port), share: "share")
        let wakeup = try SMBWakeup()
        try connect(context, wakeup)
        var delays: [Double] = []
        for _ in 0..<21 {
            let sent = Notes<Double>()
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.01)
                sent.add(SMBClock.now)
                wakeup.signal()
            }
            while sent.all.isEmpty { try context.service(until: SMBClock.now + 30, or: wakeup) }
            delays.append(SMBClock.now - sent.all[0])
            wakeup.clear()
        }
        #expect(delays.sorted()[10] < 0.01, "the median of \(delays)")
    }

    /// "localhost" lists [::1] first, where the server's port never answers. The
    /// second address is due after 100 ms.
    @Test("frequent signals do not put off the next address")
    func nextAddressUnderSignals() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let context = try SMBContext(.test(host: "localhost", port: server.port), share: "share")
        let wakeup = try SMBWakeup()
        let done = Notes<Bool>()
        defer { done.add(true) }
        Thread.detachNewThread {
            while done.all.isEmpty {
                wakeup.signal()
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        let started = SMBClock.now
        try connect(context, wakeup)
        #expect(SMBClock.now - started < 5)
    }

    @Test("a destroyed context answers what was pending and is of no more use")
    func destroyed() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let context = try SMBContext(.test(port: server.port), share: "share")
        try #require(context.connect() == 0)
        #expect(context.connected.status == nil)
        context.destroy()
        #expect(context.connected.status != nil)
        #expect(throws: SMBError(.connectionLost)) { try context.service(until: SMBClock.now, or: SMBWakeup()) }
    }
}
