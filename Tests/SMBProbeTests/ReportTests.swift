import Foundation
import Testing
@testable import SMBProbeCore

@Suite("Results and how they compare")
struct ReportTests {
    private func report(_ metrics: [ProbeMetric], seconds: Double = 5) -> ProbeReport {
        ProbeReport(
            settings: ProbeSettings(seconds: seconds),
            results: [ProbeResult(scenario: .seek, metrics: metrics)]
        )
    }

    private func change(_ old: Double, _ new: Double, _ better: ProbeMetric.Better) -> ProbeChange {
        ProbeChange(
            from: ProbeMetric("m", old, .milliseconds, better: better),
            to: ProbeMetric("m", new, .milliseconds, better: better)
        )
    }

    @Test("ten percent either way is chance")
    func changes() {
        #expect(change(100, 110, .lower) == change(100, 110, .higher))
        #expect(change(100, 110, .lower).verdict == .same)
        #expect(change(100, 111, .lower).verdict == .worse)
        #expect(change(100, 111, .higher).verdict == .better)
        #expect(change(100, 50, .lower).verdict == .better)
        #expect(change(100, 50, .higher).verdict == .worse)
        #expect(change(100, 50, .neither).verdict == .changed)
        #expect(change(100, 50, .lower).percent == -50)
    }

    @Test("a millisecond either way is chance too, however many percent it is")
    func slight() {
        #expect(change(1.5, 2.4, .lower).verdict == .same)
        #expect(change(1.5, 2.6, .lower).verdict == .worse)
        // Only for times.
        let rate = ProbeChange(
            from: ProbeMetric("m", 2, .megabytesPerSecond, better: .higher),
            to: ProbeMetric("m", 1.5, .megabytesPerSecond, better: .higher)
        )
        #expect(rate.verdict == .worse)
    }

    @Test("a change from nothing has no percentage")
    func fromZero() {
        #expect(change(0, 0, .lower).verdict == .same)
        #expect(change(0, 2, .lower).percent == nil)
        #expect(change(0, 2, .lower).verdict == .worse)
    }

    @Test("a report survives being written and read, on one line or on several")
    func coding() throws {
        var full = report([ProbeMetric("median", 1.5, .milliseconds, better: .lower)])
        full.results.append(ProbeResult(scenario: .files, note: "Fewer.", failure: "No."))
        #expect(try ProbeReport.decode(Data(full.json().utf8)) == full)
        #expect(!full.json().contains("\n"))
        #expect(try ProbeReport.decode(Data(full.json(pretty: true).utf8)) == full)
    }

    @Test("the lines a device prints are put together, whatever else is between them")
    func lines() throws {
        let first = report([ProbeMetric("median", 1, .milliseconds, better: .lower)])
        var second = first
        second.results = [ProbeResult(scenario: .connect)]
        var again = first
        again.results = [ProbeResult(scenario: .seek, failure: "Later.")]
        let log = "Launched.\r\n\(first.json())\r\n\(second.json())\n\(again.json())\nPROBE DONE\n"
        let merged = try ProbeReport.decode(Data(log.utf8))
        #expect(merged.settings == first.settings)
        #expect(merged.results.map(\.scenario) == [.connect, .seek])
        #expect(merged.results.last?.failure == "Later.")
        #expect(throws: (any Error).self) { try ProbeReport.decode(Data("PROBE DONE\n".utf8)) }
    }

    @Test("a table has a column for each report and marks what got worse")
    func table() {
        let old = report([
            ProbeMetric("median", 100, .milliseconds, better: .lower),
            ProbeMetric("stream", 50, .megabytesPerSecond, better: .higher),
        ])
        let new = report([
            ProbeMetric("median", 150, .milliseconds, better: .lower),
            ProbeMetric("stream", 52.5, .megabytesPerSecond, better: .higher),
        ])
        let table = ProbeTable.render([.init(title: "lan", report: new, baseline: old)])
        #expect(table.contains("median (ms)"))
        #expect(table.contains("150 (+50%) !"))
        #expect(table.contains("52.5 (+5%)"))
        #expect(!table.contains("52.5 (+5%) !"))

        var other = report([ProbeMetric("median", 2, .milliseconds, better: .lower)], seconds: 9)
        other.results[0].failure = nil
        let two = ProbeTable.render([.init(title: "lan", report: new), .init(title: "wan", report: other)])
        let lines = two.split(separator: "\n").map(String.init)
        #expect(lines.first?.contains("lan") == true && lines.first?.contains("wan") == true)
        // What only one has is a dash in the other.
        #expect(lines.first { $0.contains("stream") }?.hasSuffix("-") == true)
    }

    @Test("failures and notes are named under the table")
    func remarks() {
        var failed = report([])
        failed.results = [ProbeResult(scenario: .seek, failure: "No such file.")]
        failed.results.append(ProbeResult(scenario: .playback, note: "Playing did not start."))
        let table = ProbeTable.render([.init(title: "one", report: failed)])
        #expect(table.contains("seek failed: No such file."))
        #expect(table.contains("playback: Playing did not start."))
    }
}
