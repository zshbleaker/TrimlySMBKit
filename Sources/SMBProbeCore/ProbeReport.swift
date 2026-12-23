import Foundation

/// One number a scenario measured.
public struct ProbeMetric: Codable, Hashable, Sendable {
    public enum Unit: String, Codable, Sendable {
        case milliseconds = "ms"
        case seconds = "s"
        case megabytesPerSecond = "MB/s"
        case readsPerSecond = "reads/s"
        case kibibytes = "KiB"
        case count = ""
    }

    /// Which way an improvement goes.
    public enum Better: String, Codable, Sendable {
        case lower
        case higher
        /// Context for the other numbers, such as how many samples there were.
        case neither
    }

    /// Unique within its result, and what two results are compared by.
    public var name: String
    public var value: Double
    public var unit: Unit
    public var better: Better

    public init(_ name: String, _ value: Double, _ unit: Unit, better: Better) {
        self.name = name
        self.value = value
        self.unit = unit
        self.better = better
    }
}

/// What one scenario found. It holds no host, user or path.
public struct ProbeResult: Codable, Hashable, Sendable {
    public var scenario: ProbeScenario
    public var metrics: [ProbeMetric]
    /// What did not happen, so that a metric is missing.
    public var note: String?
    /// Why nothing was measured.
    public var failure: String?

    public init(scenario: ProbeScenario, metrics: [ProbeMetric] = [], note: String? = nil, failure: String? = nil) {
        self.scenario = scenario
        self.metrics = metrics
        self.note = note
        self.failure = failure
    }

    public subscript(name: String) -> ProbeMetric? {
        metrics.first { $0.name == name }
    }
}

/// The results of one run, as `smbprobe bench --json` writes them.
public struct ProbeReport: Codable, Hashable, Sendable {
    public var version = 1
    public var settings: ProbeSettings
    public var results: [ProbeResult]

    public init(settings: ProbeSettings, results: [ProbeResult] = []) {
        self.settings = settings
        self.results = results
    }

    /// As JSON, on one line unless `pretty`.
    public func json(pretty: Bool = false) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        // Every number is finite, so this cannot fail.
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Reads one JSON document, or one report on each line as a device prints
    /// them, which are put together. Lines that do not begin with `{` are
    /// skipped, so a whole console log can be given. A scenario that appears
    /// twice counts with its latest result.
    public static func decode(_ data: Data) throws -> ProbeReport {
        let decoder = JSONDecoder()
        if let report = try? decoder.decode(ProbeReport.self, from: data) { return report }
        var merged: ProbeReport?
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        where line.hasPrefix("{") {
            let report = try decoder.decode(ProbeReport.self, from: Data(line.utf8))
            guard var result = merged else {
                merged = report
                continue
            }
            for new in report.results {
                result.results.removeAll { $0.scenario == new.scenario }
                result.results.append(new)
            }
            merged = result
        }
        guard let merged else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "No report found."))
        }
        return merged
    }
}
