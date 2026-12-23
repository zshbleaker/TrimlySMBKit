import TrimlySMBKit

/// What happens beside something else: around a player, and in a folder of files.
extension ProbeRunner {
    private static let block = 1 << 20

    /// A 1 MiB `.playback` read at a new place while the file is read ahead.
    func seek(_ item: SMBItem) async throws -> ProbeResult {
        try await withFile(item) { _, file in
            let length = Int(min(Int64(Self.block), file.size))
            var places = random(for: .seek)
            let stream = ProbeStream()
            async let _: Void = stream.run(file, from: file.size / 2, priority: .readAhead)
            try await stream.settle(seconds: min(0.5, settings.seconds / 4))

            var samples: [Double] = []
            let before = stream.bytes
            let run = Stopwatch()
            while samples.count < 15 || run.seconds < settings.seconds {
                let offset = places.offset(in: file.size, length: length)
                let watch = Stopwatch()
                _ = try await file.read(offset..<offset + Int64(length), priority: .playback)
                samples.append(watch.milliseconds)
                // Time for the stream to fill the connection again, never quite
                // the same: a fixed pause would make every jump meet the stream
                // at the same point of a block, and the median jump between two
                // values from run to run.
                try await Task.sleep(for: .milliseconds(50 + Int(places.next() % 100)))
                try stream.check()
            }
            let rate = Double(stream.bytes - before) / run.seconds / 1e6
            return ProbeResult(scenario: .seek, metrics: [
                ProbeMetric("median", ProbeStatistics.median(samples) ?? 0, .milliseconds, better: .lower),
                ProbeMetric("worst", samples.max() ?? 0, .milliseconds, better: .lower),
                ProbeMetric("stream", rate, .megabytesPerSecond, better: .higher),
                ProbeMetric("jumps", Double(samples.count), .count, better: .neither),
            ])
        }
    }

    /// A `.playback` stream that always wants more, beside thumbnails.
    func mixed(_ item: SMBItem) async throws -> ProbeResult {
        try await withFile(item) { client, file in
            let other = try await thumbnailSource(besides: item, client)
            var places = random(for: .mixed)
            let stream = ProbeStream()
            async let _: Void = stream.run(file, from: file.size / 2, priority: .playback)
            try await stream.settle(seconds: min(0.5, settings.seconds / 4))

            var samples: [Double] = []
            let before = stream.bytes
            let run = Stopwatch()
            while samples.count < 3 || run.seconds < settings.seconds {
                let watch = Stopwatch()
                try await thumbnail(of: other, client, &places)
                samples.append(watch.milliseconds)
                try stream.check()
            }
            let rate = Double(stream.bytes - before) / run.seconds / 1e6
            return ProbeResult(scenario: .mixed, metrics: [
                ProbeMetric("stream", rate, .megabytesPerSecond, better: .higher),
                ProbeMetric("thumbnail, median", ProbeStatistics.median(samples) ?? 0, .milliseconds, better: .lower),
                ProbeMetric("thumbnail, worst", samples.max() ?? 0, .milliseconds, better: .lower),
                ProbeMetric("thumbnails", Double(samples.count), .count, better: .neither),
            ])
        }
    }

    /// Another file of the same folder that is large enough, the file itself
    /// when there is none.
    private func thumbnailSource(besides item: SMBItem, _ client: SMBClient) async throws -> SMBItem {
        guard let folder = item.path.parent else { return item }
        return try await client.items(in: folder)
            .filter { $0.kind == .file && $0.size >= 4 << 20 && $0.name != item.name }
            .min { $0.name < $1.name } ?? item
    }

    /// The reads a thumbnail takes, each waiting for the one before: the head of
    /// the file, its tail, and two frames.
    private func thumbnail(of item: SMBItem, _ client: SMBClient, _ places: inout ProbeRandom) async throws {
        let file = try await client.open(item)
        defer { file.close() }
        _ = try await file.read(0..<256 << 10)
        _ = try await file.read(max(file.size - (512 << 10), 0)..<file.size)
        for _ in 0..<2 {
            let offset = places.offset(in: file.size, length: Self.block)
            _ = try await file.read(offset..<offset + Int64(Self.block))
        }
    }

    /// The first 256 KiB of up to 20 files of the folder at once, as for a grid
    /// of pictures. A new client each time.
    func files() async throws -> ProbeResult {
        // A file at the top of a share has the share as its folder.
        guard let folder = path.parent else { throw ProbeFailure.noFiles }
        var listings: [Double] = [], firsts: [Double] = [], lasts: [Double] = []
        var count = 0
        let run = Stopwatch()
        while firsts.count < 3 || (firsts.count < 15 && run.seconds < settings.seconds) {
            let client = makeClient()
            defer { client.close() }
            let listing = Stopwatch()
            let items = try await client.items(in: folder)
                .filter { $0.kind == .file && $0.size > 0 }
                .sorted { $0.name < $1.name }
                .prefix(20)
            guard !items.isEmpty else { throw ProbeFailure.noFiles }
            listings.append(listing.milliseconds)
            count = items.count

            let watch = Stopwatch()
            let arrivals = try await withThrowingTaskGroup(of: Double.self) { group in
                for item in items {
                    group.addTask {
                        let file = try await client.open(item)
                        defer { file.close() }
                        _ = try await file.read(0..<256 << 10)
                        return watch.milliseconds
                    }
                }
                var arrivals: [Double] = []
                while let arrival = try await group.next() { arrivals.append(arrival) }
                return arrivals
            }
            firsts.append(arrivals.min() ?? 0)
            lasts.append(arrivals.max() ?? 0)
        }
        let listing = ProbeStatistics.median(listings) ?? 0
        let last = ProbeStatistics.median(lasts) ?? 0
        return ProbeResult(scenario: .files, metrics: [
            ProbeMetric("listing", listing, .milliseconds, better: .lower),
            ProbeMetric("first file", ProbeStatistics.median(firsts) ?? 0, .milliseconds, better: .lower),
            ProbeMetric("last file", last, .milliseconds, better: .lower),
            ProbeMetric("total", listing + last, .milliseconds, better: .lower),
            ProbeMetric("files", Double(count), .count, better: .neither),
        ])
    }
}
