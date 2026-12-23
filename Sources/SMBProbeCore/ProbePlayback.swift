import TrimlySMBKit

/// Playing a file without decoding it: bytes are asked for as a player would
/// and used up at the bit rate, see ``PlaybackBuffer``.
extension ProbeRunner {
    /// How far ahead of the playhead the player keeps asking, in seconds.
    private static let ahead = 10.0
    /// What playing reaches within this time is asked for as `.playback`, the
    /// rest as `.readAhead`.
    private static let soon = 3.0

    private enum Event: Sendable {
        case arrived(Range<Int64>)
        /// Time has passed.
        case tick
    }

    /// Plays for `seconds`, with one jump half way.
    func playback(_ item: SMBItem) async throws -> ProbeResult {
        try await withFile(item) { _, file in
            let rate = settings.megabitsPerSecond * 1e6 / 8
            // Four reads or more for each second of picture, of 64 KiB to 1 MiB.
            let block = Int(min(max(rate / 4, 65_536), 1_048_576))
            var buffer = PlaybackBuffer(size: file.size, bytesPerSecond: rate)
            // Somewhere in the second half, with room to play on.
            var places = random(for: .playback)
            let half = file.size / 2
            let room = file.size - half - Int64(settings.seconds * rate)
            let target = half + places.offset(in: max(room, 0), length: 0)

            let run = Stopwatch()
            try await play(file, &buffer, block: block, run: run, until: settings.seconds / 2)
            buffer.jump(to: target, at: run.seconds)
            try await play(file, &buffer, block: block, run: run, until: settings.seconds)
            buffer.finish(at: run.seconds)
            return Self.result(of: buffer)
        }
    }

    private func play(
        _ file: SMBFile, _ buffer: inout PlaybackBuffer, block: Int, run: Stopwatch, until end: Double
    ) async throws {
        try await withThrowingTaskGroup(of: Event.self) { group in
            // Leaving cancels what has been asked for, as a jump does.
            defer { group.cancelAll() }
            func tick() {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(20))
                    return .tick
                }
            }
            tick()
            var outstanding = 0
            while true {
                buffer.advance(to: run.seconds)
                guard run.seconds < end else { return }
                // As much as the connection is worth having on its way, more
                // would only wait in line.
                while outstanding < max(file.readWindow, 2 * block),
                      let range = buffer.request(block, ahead: Self.ahead) {
                    let priority: SMBPriority = buffer.isDue(range, within: Self.soon) ? .playback : .readAhead
                    outstanding += range.count
                    group.addTask {
                        _ = try await file.read(range, priority: priority)
                        return .arrived(range)
                    }
                }
                switch try await group.next() {
                case .arrived(let range):
                    outstanding -= range.count
                    buffer.received(range, at: run.seconds)
                case .tick, nil:
                    tick()
                }
            }
        }
    }

    private static func result(of buffer: PlaybackBuffer) -> ProbeResult {
        var metrics: [ProbeMetric] = []
        var notes: [String] = []
        if let start = buffer.startTime {
            metrics.append(ProbeMetric("start", start * 1_000, .milliseconds, better: .lower))
        } else {
            notes.append("Playing did not start before the jump.")
        }
        if let resume = buffer.resumeTime {
            metrics.append(ProbeMetric("resume after jump", resume * 1_000, .milliseconds, better: .lower))
        } else {
            notes.append("Playing did not go on after the jump.")
        }
        metrics.append(ProbeMetric("stalls", Double(buffer.stalls), .count, better: .lower))
        metrics.append(ProbeMetric("stalled", buffer.stalledSeconds * 1_000, .milliseconds, better: .lower))
        if let smallest = buffer.smallestBuffer {
            metrics.append(ProbeMetric("smallest buffer", smallest, .seconds, better: .higher))
        }
        if buffer.state == .ended { notes.append("The end of the file was reached.") }
        return ProbeResult(
            scenario: .playback, metrics: metrics, note: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }
}
