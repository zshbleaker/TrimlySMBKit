import Foundation
import SMBProbeCore
import TrimlySMBKit

/// `bench` and `report`.
extension SMBProbe {
    /// Returns 1 when a scenario failed, with the others' results printed.
    static func bench(
        _ path: SMBPath, _ arguments: Arguments, on server: ProbeServer
    ) async throws -> Int32 {
        // Before measuring, so that a wrong file does not waste the run.
        let baseline = try arguments.compare.map(load)
        let settings = ProbeSettings(
            seconds: arguments.seconds, megabitsPerSecond: arguments.bitrate, encrypted: arguments.encrypt
        )
        let runner = ProbeRunner(server: server, path: path, settings: settings)
        let file = try await runner.check()

        var report = ProbeReport(settings: settings)
        defer { Terminal.endProgress() }
        for scenario in arguments.scenarios {
            Terminal.progress("measuring \(scenario.rawValue)")
            report.results.append(try await runner.run(scenario, on: file))
        }
        Terminal.endProgress()

        let table = ProbeTable.render([.init(title: "result", report: report, baseline: baseline)])
        if arguments.json {
            print(report.json(pretty: true))
            if baseline != nil { Terminal.error(table) }
        } else {
            print(table)
        }
        let failures = report.results.filter { $0.failure != nil }
        for result in failures {
            Terminal.error("smbprobe: \(result.scenario.rawValue) failed. \(result.failure ?? "")")
        }
        return failures.isEmpty ? 0 : 1
    }

    /// Saved results as one table, or one of them as JSON.
    static func report(_ files: [String], _ arguments: Arguments) throws {
        var isFolder: ObjCBool = false
        if let compare = arguments.compare {
            _ = FileManager.default.fileExists(atPath: compare, isDirectory: &isFolder)
            guard isFolder.boolValue || files.count == 1 else {
                throw UsageError("With several reports, --compare names a folder.")
            }
        }
        guard !arguments.json || files.count == 1 else { throw UsageError("--json takes one report.") }

        let columns = try files.map { word in
            // NAME=FILE, unless the = belongs to a path.
            let parts = word.split(separator: "=", maxSplits: 1).map(String.init)
            let isNamed = parts.count == 2 && !parts[0].contains("/")
            let file = isNamed ? parts[1] : word
            let title = isNamed ? parts[0] : URL(filePath: file).deletingPathExtension().lastPathComponent
            var column = ProbeTable.Column(title: title, report: try load(file))
            if let compare = arguments.compare {
                let earlier = isFolder.boolValue ? "\(compare)/\(title).json" : compare
                if isFolder.boolValue, !FileManager.default.fileExists(atPath: earlier) {
                    Terminal.error("No earlier result for \(title).")
                } else {
                    column.baseline = try load(earlier)
                }
            }
            return column
        }
        if arguments.json, let column = columns.first {
            print(column.report.json(pretty: true))
            if column.baseline != nil { Terminal.error(ProbeTable.render(columns)) }
        } else {
            print(ProbeTable.render(columns))
        }
    }

    private static func load(_ file: String) throws -> ProbeReport {
        guard let data = FileManager.default.contents(atPath: file) else {
            throw CommandError("Could not read \(file).")
        }
        do {
            return try ProbeReport.decode(data)
        } catch {
            throw CommandError("\(file) holds no results of smbprobe.")
        }
    }
}
