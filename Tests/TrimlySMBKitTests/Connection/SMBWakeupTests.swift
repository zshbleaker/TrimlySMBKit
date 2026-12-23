import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("SMB wakeup", .timeLimit(.minutes(1)))
struct SMBWakeupTests {
    /// Runs `action` on a thread of its own after `seconds`.
    private func after(_ seconds: Double, _ action: @escaping @Sendable () -> Void) {
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: seconds)
            action()
        }
    }

    @Test("a signal before the wait ends it")
    func before() throws {
        let wakeup = try SMBWakeup()
        wakeup.signal()
        #expect(wakeup.wait(until: SMBClock.now + 30))
    }

    @Test("a signal during the wait ends it")
    func during() throws {
        let wakeup = try SMBWakeup()
        let started = SMBClock.now
        after(0.1) { wakeup.signal() }
        #expect(wakeup.wait(until: started + 30))
        #expect(SMBClock.now - started < 10)
    }

    @Test("a signal after the wait counts for the next one")
    func afterwards() throws {
        let wakeup = try SMBWakeup()
        #expect(!wakeup.wait(until: SMBClock.now))
        wakeup.signal()
        #expect(wakeup.wait(until: SMBClock.now + 30))
        wakeup.clear()
        #expect(!wakeup.wait(until: SMBClock.now))
        wakeup.signal()
        #expect(wakeup.wait(until: SMBClock.now + 30))
    }

    /// More than a pipe holds, so writing a byte for each would block.
    @Test("any number of signals is one")
    func coalescing() throws {
        let wakeup = try SMBWakeup()
        for _ in 0..<200_000 { wakeup.signal() }
        wakeup.clear()
        #expect(!wakeup.wait(until: SMBClock.now))
        wakeup.clear()
        wakeup.signal()
        #expect(wakeup.wait(until: SMBClock.now))
    }

    @Test("without a signal the wait lasts until its deadline")
    func deadline() throws {
        let wakeup = try SMBWakeup()
        let deadline = SMBClock.now + 0.1
        while SMBClock.now < deadline { #expect(!wakeup.wait(until: deadline)) }
        #expect(!wakeup.wait(until: SMBClock.now - 1))
    }

    /// The signalling side only ever says "look again", so what counts is that
    /// the last thing stored is always seen.
    @Test("no news is missed under constant signalling")
    func noLostSignal() throws {
        let wakeup = try SMBWakeup()
        let notes = Notes<Int>()
        let count = 20_000
        Thread.detachNewThread {
            for number in 1...count {
                if number.isMultiple(of: 100) { notes.add(number) }
                wakeup.signal()
            }
        }
        while true {
            wakeup.clear()
            if notes.all.last == count { break }
            try #require(wakeup.wait(until: SMBClock.now + 30), "a signal was lost")
        }
    }

    /// Two for each instance would add up to 4000.
    @Test("descriptors are closed, also when the last reference is the signalling side's")
    func descriptors() throws {
        let before = openDescriptorCount()
        for number in 0..<2_000 {
            let wakeup = try SMBWakeup()
            if number.isMultiple(of: 20) { after(0) { wakeup.signal() } } else { wakeup.signal() }
        }
        #expect(openDescriptorCount() < before + 1_000)
    }
}
