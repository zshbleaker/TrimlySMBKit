import Foundation

/// What some values a server sends mean.
enum SMBServerValue {
    /// The date libsmb2 made of a FILETIME, 100 ns ticks since 1601. `nil` for
    /// zero ticks, which is how a server says that it has none.
    static func date(seconds: UInt64, nanoseconds: UInt64) -> Date? {
        let seconds = Int64(bitPattern: seconds) // below zero before 1970
        let microseconds = Int64(nanoseconds / 1_000)
        if seconds == -11_644_473_600, microseconds == 0 { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(microseconds) / 1_000_000)
    }

    /// Whether a share holds files for people. That is a disk share, also a
    /// temporary (0x4…) or clustered one (0x0E…). Bit 31 marks an administrative
    /// share, and so does a name ending in `$` (`IPC$`, `C$`, `home$`).
    static func isVisibleShare(_ name: String, type: UInt32) -> Bool {
        SMBPath.isValidComponent(name) && !name.hasSuffix("$") && type & ~0x4E00_0000 == 0
    }
}
