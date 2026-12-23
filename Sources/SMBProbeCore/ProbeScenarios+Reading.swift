import TrimlySMBKit

/// One reader at a time: connecting, reading in order and reading here and there.
extension ProbeRunner {
    private static let smallRead = 16 << 10
    private static let concurrentReads = 16

    /// Name lookup, login, open and the first READ.
    func connect() async throws -> ProbeResult {
        var samples: [Double] = []
        let run = Stopwatch()
        // Where a connect is quick there is time for more of them, which steadies
        // the median.
        while samples.count < 5 || (samples.count < 15 && run.seconds < settings.seconds) {
            let client = makeClient()
            defer { client.close() }
            let watch = Stopwatch()
            let file = try await client.open(path)
            _ = try await file.read(0..<1)
            samples.append(watch.milliseconds)
            file.close()
        }
        return ProbeResult(scenario: .connect, metrics: [
            ProbeMetric("median", ProbeStatistics.median(samples) ?? 0, .milliseconds, better: .lower),
            ProbeMetric("worst", samples.max() ?? 0, .milliseconds, better: .lower),
            ProbeMetric("connects", Double(samples.count), .count, better: .neither),
        ])
    }

    func sequential(_ item: SMBItem) async throws -> ProbeResult {
        try await withFile(item) { _, file in
            // From the middle, where a server has not read ahead for the header.
            var position = file.size / 2
            if file.size - position < 8 << 20 { position = 0 }
            // Not counted: connecting, and the window growing.
            let warmUp = min(0.5, settings.seconds / 4)
            let run = Stopwatch()
            var counting: Stopwatch?
            var bytes = 0
            while true {
                for try await chunk in file.chunks(in: position..<file.size) {
                    if let counting {
                        bytes += chunk.count
                        guard counting.seconds >= settings.seconds else { continue }
                        return ProbeResult(scenario: .sequential, metrics: [
                            ProbeMetric(
                                "throughput", Double(bytes) / counting.seconds / 1e6, .megabytesPerSecond,
                                better: .higher
                            ),
                            ProbeMetric("read window", Double(file.readWindow >> 10), .kibibytes, better: .neither),
                        ])
                    } else if run.seconds >= warmUp {
                        counting = Stopwatch()
                    }
                }
                position = 0
            }
        }
    }

    func random(_ item: SMBItem) async throws -> ProbeResult {
        try await withFile(item) { _, file in
            let length = Int(min(Int64(Self.smallRead), file.size))
            var places = random(for: .random)
            func next() -> Range<Int64> {
                let offset = places.offset(in: file.size, length: length)
                return offset..<offset + Int64(length)
            }
            // Connects and opens, outside the measurement.
            _ = try await file.read(0..<Int64(length))

            var alone: [Double] = []
            let first = Stopwatch()
            while alone.isEmpty || first.seconds < settings.seconds / 2 {
                let watch = Stopwatch()
                _ = try await file.read(next())
                alone.append(watch.milliseconds)
            }
            let aloneSeconds = first.seconds

            var together: [Double] = []
            let second = Stopwatch()
            try await withThrowingTaskGroup(of: Double.self) { group in
                func add() {
                    let range = next()
                    group.addTask {
                        let watch = Stopwatch()
                        _ = try await file.read(range)
                        return watch.milliseconds
                    }
                }
                for _ in 0..<Self.concurrentReads { add() }
                while let milliseconds = try await group.next() {
                    together.append(milliseconds)
                    if second.seconds < settings.seconds / 2 { add() }
                }
            }
            let togetherSeconds = second.seconds

            func metrics(_ name: String, _ samples: [Double], _ seconds: Double) -> [ProbeMetric] {
                [
                    ProbeMetric("\(name), median", ProbeStatistics.median(samples) ?? 0, .milliseconds, better: .lower),
                    ProbeMetric("\(name), p95", ProbeStatistics.percentile(95, of: samples) ?? 0, .milliseconds, better: .lower),
                    ProbeMetric("\(name), rate", Double(samples.count) / seconds, .readsPerSecond, better: .higher),
                ]
            }
            return ProbeResult(
                scenario: .random,
                metrics: metrics("1 at a time", alone, aloneSeconds)
                    + metrics("\(Self.concurrentReads) at a time", together, togetherSeconds)
            )
        }
    }
}
