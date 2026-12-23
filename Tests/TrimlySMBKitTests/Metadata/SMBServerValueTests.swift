import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("Values a server sends")
struct SMBServerValueTests {
    /// What libsmb2 makes of a FILETIME, in `lib/timestamps.c`.
    private func stat(_ ticks: UInt64) -> (seconds: UInt64, nanoseconds: UInt64) {
        let epoch: UInt64 = 116_444_736_000_000_000
        let nanoseconds = ticks / 10 % 1_000_000 * 1_000
        guard ticks < epoch else { return ((ticks - epoch) / 10_000_000, nanoseconds) }
        return (UInt64(bitPattern: -Int64((epoch - ticks + 9_999_999) / 10_000_000)), nanoseconds)
    }

    @Test("dates come out right on both sides of 1970")
    func dates() throws {
        let days: [Double] = [-134_774, -100_000, -25_567, -1, 0, 1, 20_000, 60_000]
        let microsecondsOfDay: [UInt64] = [0, 1, 44_838, 44_839, 500_000, 999_999, 43_200_707_071]
        for day in days {
            for offset in microsecondsOfDay where day != -134_774 || offset != 0 {
                let ticks = UInt64((day + 134_774) * 86_400) * 10_000_000 + offset * 10
                let (seconds, nanoseconds) = stat(ticks)
                let date = try #require(SMBServerValue.date(seconds: seconds, nanoseconds: nanoseconds))
                let expected = day * 86_400 + Double(offset) / 1_000_000
                #expect(abs(date.timeIntervalSince1970 - expected) < 0.000_002, "day \(day), \(offset) µs")
            }
        }
    }

    @Test("a server without a date sends zero, and garbage does not trap")
    func missingAndAbsurdDates() {
        let none = stat(0)
        #expect(SMBServerValue.date(seconds: none.seconds, nanoseconds: none.nanoseconds) == nil)
        for ticks: UInt64 in [.max, .max / 2, .max / 2 + 1] {
            let absurd = stat(ticks)
            #expect(SMBServerValue.date(seconds: absurd.seconds, nanoseconds: absurd.nanoseconds) != nil)
        }
        #expect(SMBServerValue.date(seconds: .max, nanoseconds: .max) != nil)
    }

    @Test("disk shares are shown, administrative ones and devices are not", arguments: [
        ("Movies", 0, true), ("Temporary", 0x4000_0000, true), ("Clustered", 0x0E00_0000, true),
        ("home$", 0, false), ("backstage", 0x8000_0000, false), ("IPC$", 0x8000_0003, false),
        ("Printer", 1, false), ("Gadget", 7, false), ("", 0, false), ("a/b", 0, false),
    ] as [(String, UInt32, Bool)])
    func shares(name: String, type: UInt32, isVisible: Bool) {
        #expect(SMBServerValue.isVisibleShare(name, type: type) == isVisible)
    }
}
