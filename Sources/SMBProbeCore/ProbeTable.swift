import Foundation

/// How a metric changed from an earlier result to a later one.
public struct ProbeChange: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable {
        case better
        case worse
        /// Within ``tolerance``.
        case same
        /// Different, for a metric that is neither better nor worse.
        case changed
    }

    /// The change in percent that is put down to chance.
    public static let tolerance = 10.0
    /// And a change in time of no more than this many milliseconds, which is
    /// what it takes a system to wake a thread when it is busy.
    public static let toleratedMilliseconds = 1.0

    /// `nil` when the earlier value was 0 and this one is not.
    public var percent: Double?
    public var verdict: Verdict

    public init(from old: ProbeMetric, to new: ProbeMetric) {
        let difference = new.value - old.value
        percent = difference == 0 ? 0 : old.value == 0 ? nil : difference / abs(old.value) * 100
        let isSlight = new.unit == .milliseconds && abs(difference) <= Self.toleratedMilliseconds
        if isSlight || percent.map({ abs($0) <= Self.tolerance }) == true {
            verdict = .same
        } else {
            switch new.better {
            case .lower: verdict = difference < 0 ? .better : .worse
            case .higher: verdict = difference > 0 ? .better : .worse
            case .neither: verdict = .changed
            }
        }
    }
}

/// Results side by side as plain text: a row for each metric, a column for each
/// report.
public enum ProbeTable {
    public struct Column: Sendable {
        public var title: String
        public var report: ProbeReport
        /// An earlier report to show the change against.
        public var baseline: ProbeReport?

        public init(title: String, report: ProbeReport, baseline: ProbeReport? = nil) {
            self.title = title
            self.report = report
            self.baseline = baseline
        }
    }

    public static func render(_ columns: [Column]) -> String {
        var rows: [(label: String, cells: [String])] = []
        var remarks: [String] = []
        rows.append(("", columns.map(\.title)))
        rows.append(("seconds", columns.map { number($0.report.settings.seconds, .count) }))
        rows.append(("playback Mbit/s", columns.map { number($0.report.settings.megabitsPerSecond, .count) }))
        for scenario in ProbeScenario.allCases {
            let results = columns.map { column in column.report.results.first { $0.scenario == scenario } }
            guard results.contains(where: { $0 != nil }) else { continue }
            rows.append((scenario.rawValue, columns.map { _ in "" }))
            var metrics: [ProbeMetric] = []
            for metric in results.compactMap({ $0 }).flatMap(\.metrics)
            where !metrics.contains(where: { $0.name == metric.name }) {
                metrics.append(metric)
            }
            for metric in metrics {
                let unit = metric.unit == .count ? "" : " (\(metric.unit.rawValue))"
                let cells = zip(columns, results).map { column, result in
                    guard let value = result?[metric.name] else { return "-" }
                    let text = number(value.value, value.unit)
                    let earlier = column.baseline?.results.first { $0.scenario == scenario }?[metric.name]
                    guard let earlier else { return text }
                    return text + " " + describe(ProbeChange(from: earlier, to: value), from: earlier)
                }
                rows.append(("  " + metric.name + unit, cells))
            }
            for (column, result) in zip(columns, results) {
                let prefix = columns.count > 1 ? "\(column.title), \(scenario.rawValue)" : scenario.rawValue
                if let failure = result?.failure { remarks.append("\(prefix) failed: \(failure)") }
                if let note = result?.note { remarks.append("\(prefix): \(note)") }
            }
        }

        let labelWidth = rows.map(\.label.count).max() ?? 0
        let widths = columns.indices.map { index in rows.map { $0.cells[index].count }.max() ?? 0 }
        var lines = rows.map { row in
            var line = row.label.padding(toLength: labelWidth, withPad: " ", startingAt: 0)
            for (cell, width) in zip(row.cells, widths) {
                line += "  " + String(repeating: " ", count: width - cell.count) + cell
            }
            while line.hasSuffix(" ") { line.removeLast() }
            return line
        }
        if columns.contains(where: { $0.baseline != nil }) {
            remarks.append(
                "In brackets: the change. ! marks one for the worse beyond "
                    + "\(Int(ProbeChange.tolerance)) % and, for a time, "
                    + "\(Int(ProbeChange.toleratedMilliseconds)) ms."
            )
            for column in columns {
                guard let baseline = column.baseline, baseline.settings != column.report.settings else { continue }
                remarks.append("\(column.title): measured with other settings than the earlier result.")
            }
        }
        if !remarks.isEmpty { lines += [""] + remarks }
        return lines.joined(separator: "\n")
    }

    static func number(_ value: Double, _ unit: ProbeMetric.Unit) -> String {
        let digits = value == value.rounded() || abs(value) >= 100 ? 0 : abs(value) >= 10 ? 1 : 2
        return String(format: "%.\(digits)f", value)
    }

    private static func describe(_ change: ProbeChange, from old: ProbeMetric) -> String {
        let text = change.percent.map { String(format: "%+.0f%%", $0) } ?? "was \(number(old.value, old.unit))"
        return "(\(text))" + (change.verdict == .worse ? " !" : "  ")
    }
}
