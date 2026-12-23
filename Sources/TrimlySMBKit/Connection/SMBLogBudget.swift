/// Lets a few lines through per interval and counts the rest, so a file that
/// keeps failing cannot flood the log.
struct SMBLogBudget {
    private let lines: Int
    private let seconds: Double
    private var start = -Double.infinity
    private var used = 0
    private var dropped = 0

    init(lines: Int, seconds: Double) {
        self.lines = lines
        self.seconds = seconds
    }

    /// What to append to the line, or `nil` when it must not be written.
    mutating func admit(now: Double) -> String? {
        if now - start >= seconds {
            start = now
            used = 0
        }
        guard used < lines else {
            dropped += 1
            return nil
        }
        used += 1
        defer { dropped = 0 }
        return dropped > 0 ? " suppressed=\(dropped)" : ""
    }
}
