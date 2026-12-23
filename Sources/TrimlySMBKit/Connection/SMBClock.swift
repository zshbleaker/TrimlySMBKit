import Darwin

/// The clock behind every deadline and duration: seconds of uptime, which stand
/// still while the device sleeps.
///
/// It is read with `clock_gettime_nsec_np` because Foundation's `systemUptime`
/// and `mach_absolute_time` would need an entry in the privacy manifest.
enum SMBClock {
    static var now: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    /// The timeout for a `poll` that must not outlast `deadline`. Rounded up, so
    /// that the deadline has passed when the time is over.
    static func pollTimeout(until deadline: Double) -> Int32 {
        Int32(min(max((deadline - now) * 1_000, 0), Double(Int32.max)).rounded(.up))
    }

    /// For the log.
    static func milliseconds(since start: Double) -> Int { Int((now - start) * 1_000) }
}

extension Duration {
    var seconds: Double { self / .seconds(1) }
}
