import Network
import Observation
import TrimlySMBKit
import UIKit

/// The fields of the form and the run they describe. Nothing is stored.
///
/// What a run finds is also printed, for the script that started the app: one
/// report on one line for each scenario, which `smbprobe report` puts together,
/// and `PROBE DONE` after the last.
@MainActor @Observable
final class ProbeModel {
    var host: String
    var port: String
    var user: String
    var password: String
    var domain: String
    var path: String
    var scenarios: String
    var seconds: String
    var megabitsPerSecond: String
    var requiresEncryption: Bool

    private(set) var results: [ProbeResult] = []
    /// What is going on, or why nothing was measured.
    private(set) var status = ""
    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    /// Set up by the environment to run without anybody at the remote.
    private(set) var startsByItself: Bool
    private let isVerbose: Bool

    init(environment: [String: String]) {
        host = environment["SMB_HOST"] ?? ""
        port = environment["SMB_PORT"] ?? "445"
        user = environment["SMB_USER"] ?? ""
        password = environment["SMB_PASSWORD"] ?? ""
        domain = environment["SMB_DOMAIN"] ?? ""
        path = environment["SMB_FILE"] ?? ""
        scenarios = environment["SMB_SCENARIOS"] ?? ""
        seconds = environment["SMB_SECONDS"] ?? "10"
        megabitsPerSecond = environment["SMB_BITRATE"] ?? "100"
        requiresEncryption = environment["SMB_ENCRYPT"] == "1"
        isVerbose = environment["SMB_VERBOSE"] == "1"
        startsByItself = environment["SMB_FILE"]?.isEmpty == false
    }

    /// Once, however often the view appears.
    func startIfAsked() {
        guard startsByItself else { return }
        startsByItself = false
        run()
    }

    func run() {
        guard task == nil else { return }
        results = []
        // Somebody waits for the numbers; the screen saver would suspend the app.
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            do {
                try await measure()
                status = "Done."
            } catch is CancellationError {
                status = "Stopped."
            } catch {
                status = error is FieldError ? "\(error.localizedDescription)" : ProbeRunner.sentence(for: error)
                Self.write("PROBE FAILED \(status)")
            }
            Self.write("PROBE DONE")
            UIApplication.shared.isIdleTimerDisabled = false
            task = nil
        }
    }

    func stop() {
        task?.cancel()
    }

    private struct FieldError: LocalizedError {
        let errorDescription: String?
        init(_ sentence: String) { errorDescription = sentence }
    }

    private func measure() async throws {
        guard !host.isEmpty else { throw FieldError("Name the server.") }
        guard let port = UInt16(port), port > 0 else { throw FieldError("The port is a number from 1 to 65535.") }
        guard let seconds = Double(seconds), seconds > 0, seconds <= 3_600 else {
            throw FieldError("Seconds is a number above 0.")
        }
        guard let bitrate = Double(megabitsPerSecond), bitrate > 0, bitrate.isFinite else {
            throw FieldError("The bit rate is a number above 0.")
        }
        let names = scenarios.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard names.allSatisfy({ ProbeScenario(rawValue: $0) != nil }) else {
            throw FieldError("The scenarios are \(ProbeScenario.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let chosen = names.isEmpty ? ProbeScenario.allCases : ProbeScenario.allCases.filter { names.contains($0.rawValue) }

        let log = isVerbose
            ? SMBLog(minimumLevel: .debug) { level, message in
                FileHandle.standardError.write(Data("\(level) \(message)\n".utf8))
            }
            : .disabled
        let server = ProbeServer(
            host: host, port: port,
            credentials: user.isEmpty ? .guest : SMBCredentials(user: user, password: password, domain: domain),
            log: log
        )
        let settings = ProbeSettings(seconds: seconds, megabitsPerSecond: bitrate, encrypted: requiresEncryption)
        let runner = ProbeRunner(server: server, path: try SMBPath(path), settings: settings)

        status = "Connecting"
        // Numbers over Wi-Fi and over a cable do not compare.
        Self.write("info [PROBE] network=\(await Self.network())")
        let file = try await runner.check()
        for scenario in chosen {
            status = "Measuring \(scenario.rawValue)"
            let result = try await runner.run(scenario, on: file)
            results.append(result)
            Self.write(ProbeReport(settings: settings, results: [result]).json())
        }
    }

    /// What the default route of the device goes over.
    private static func network() async -> String {
        for await path in NWPathMonitor() {
            if path.usesInterfaceType(.wiredEthernet) { return "wired" }
            return path.usesInterfaceType(.wifi) ? "wifi" : "other"
        }
        return "unknown"
    }

    /// Unbuffered, so that a line is there as soon as it is true.
    private static func write(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}
