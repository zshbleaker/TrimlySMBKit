import Foundation
import Synchronization
import TrimlySMBKit

/// Why a scenario could not measure anything, apart from ``SMBError``.
public enum ProbeFailure: Error, LocalizedError {
    case emptyFile
    case noFiles
    case tooLong(seconds: Double)

    public var errorDescription: String? {
        switch self {
        case .emptyFile: "The file is empty."
        case .noFiles: "The folder holds no file to read."
        case .tooLong(let seconds): "It did not finish within \(Int(seconds)) seconds."
        }
    }
}

/// Measures how one server serves one file.
///
/// ```swift
/// let runner = ProbeRunner(server: server, path: "Movies/clip.mov", settings: ProbeSettings())
/// let file = try await runner.check()
/// for scenario in ProbeScenario.allCases {
///     let result = try await runner.run(scenario, on: file)
/// }
/// ```
///
/// Each scenario makes clients of its own, so no connection is left over from
/// the one before.
public struct ProbeRunner: Sendable {
    let server: ProbeServer
    let path: SMBPath
    public let settings: ProbeSettings

    public init(server: ProbeServer, path: SMBPath, settings: ProbeSettings) {
        self.server = server
        self.path = path
        self.settings = settings
    }

    /// Asks for the file, so that a wrong password or path is one error and not
    /// one for every scenario.
    ///
    /// - Throws: ``SMBError``, or ``ProbeFailure/emptyFile``.
    public func check() async throws -> SMBItem {
        let client = makeClient()
        defer { client.close() }
        let item = try await client.item(at: path)
        guard item.kind == .file else { throw SMBError(.notAFile) }
        guard item.size > 0 else { throw ProbeFailure.emptyFile }
        return item
    }

    /// Runs one scenario. A failure is part of the result; this throws only when
    /// the task is cancelled.
    public func run(_ scenario: ProbeScenario, on file: SMBItem) async throws(CancellationError) -> ProbeResult {
        // Measuring takes `seconds`. The rest is for connecting, which alone can
        // take a minute when a server has to wake up.
        let limit = 2 * settings.seconds + 90
        do {
            let result = try await Self.within(seconds: limit) { try await measure(scenario, on: file) }
            guard !Task.isCancelled else { throw CancellationError() }
            return result
        } catch {
            guard !Task.isCancelled else { throw CancellationError() }
            return ProbeResult(scenario: scenario, failure: Self.sentence(for: error))
        }
    }

    private func measure(_ scenario: ProbeScenario, on file: SMBItem) async throws -> ProbeResult {
        switch scenario {
        case .connect: try await connect()
        case .sequential: try await sequential(file)
        case .random: try await random(file)
        case .seek: try await seek(file)
        case .mixed: try await mixed(file)
        case .files: try await files()
        case .playback: try await playback(file)
        }
    }

    /// One sentence without a host, user or path.
    public static func sentence(for error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? "Something unexpected went wrong."
    }

    static func within<Value: Sendable>(
        seconds: Double, _ work: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw ProbeFailure.tooLong(seconds: seconds)
            }
            defer { group.cancelAll() }
            // There are two tasks, so there is a first.
            return try await group.next()!
        }
    }

    // MARK: For the scenarios

    /// A client with a pool of its own.
    func makeClient() -> SMBClient {
        var configuration = SMBConfiguration()
        if settings.encrypted { configuration.encryption = .required }
        return SMBClient(
            host: server.host, port: server.port, credentials: server.credentials,
            configuration: configuration, pool: SMBConnectionPool(log: server.log)
        )
    }

    /// Runs `body` with the file open on a new client.
    func withFile<Value>(
        _ item: SMBItem, _ body: (SMBClient, SMBFile) async throws -> Value
    ) async throws -> Value {
        let client = makeClient()
        defer { client.close() }
        let file = try await client.open(item)
        defer { file.close() }
        return try await body(client, file)
    }

    /// The places a scenario reads, the same in every run.
    func random(for scenario: ProbeScenario) -> ProbeRandom {
        let index = ProbeScenario.allCases.firstIndex(of: scenario) ?? 0
        return ProbeRandom(seed: settings.seed &* 1_000 &+ UInt64(index))
    }
}

/// Time since it was made.
struct Stopwatch: Sendable {
    private let start = ContinuousClock.now
    var seconds: Double { (ContinuousClock.now - start) / .seconds(1) }
    var milliseconds: Double { seconds * 1_000 }
}

/// Reads a file in order, over and over, until cancelled, and counts what
/// arrives: the other traffic of a scenario.
final class ProbeStream: Sendable {
    private struct State {
        var bytes: Int64 = 0
        var error: (any Error)?
    }
    private let state = Mutex(State())

    var bytes: Int64 { state.withLock { $0.bytes } }

    /// From `position` to the end, then from the start again.
    func run(_ file: SMBFile, from position: Int64, priority: SMBPriority) async {
        var position = position
        do {
            while !Task.isCancelled {
                for try await chunk in file.chunks(in: position..<file.size, priority: priority) {
                    state.withLock { $0.bytes += Int64(chunk.count) }
                }
                position = 0
            }
        } catch {
            state.withLock { $0.error = error }
        }
    }

    /// Waits for the first bytes and then for `seconds` more, so that the
    /// connection is at full speed.
    func settle(seconds: Double) async throws {
        while bytes == 0 {
            try check()
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .seconds(seconds))
        try check()
    }

    /// A stream that has stopped makes a measurement beside it meaningless.
    func check() throws {
        if let error = state.withLock({ $0.error }) { throw error }
    }
}
