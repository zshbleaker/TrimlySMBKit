import Foundation
import SMBProbeCore
import TrimlySMBKit

/// Something that stops a command, as one sentence.
struct CommandError: LocalizedError {
    let errorDescription: String?

    init(_ sentence: String) { errorDescription = sentence }

    /// For the local file system, with what the system says.
    static func system(_ what: String, _ code: Int32 = errno) -> CommandError {
        CommandError("\(what): \(String(cString: strerror(code))).")
    }
}

@main
struct SMBProbe {
    static func main() async {
        exit(await run(Array(CommandLine.arguments.dropFirst())))
    }

    /// The exit code: 0, 1 when something failed, 2 for a command line that
    /// cannot be run, 130 when interrupted.
    static func run(_ words: [String]) async -> Int32 {
        do {
            let environment = ProcessInfo.processInfo.environment
            let arguments = try Arguments.parse(words, environment: environment)
            switch arguments.command {
            case .help:
                print(Arguments.usage)
                return 0
            case .report(let files):
                try report(files, arguments)
                return 0
            case .discover:
                return try await untilInterrupted { try await discover(arguments) }
            default:
                // Before the signals are caught, so that Ctrl-C ends the prompt.
                let server = try server(arguments, environment: environment)
                return try await untilInterrupted { try await perform(arguments, on: server) }
            }
        } catch let error as UsageError {
            Terminal.error("smbprobe: \(error.message)")
            return 2
        } catch {
            let isCancelled = error is CancellationError || (error as? SMBError)?.code == .cancelled
            Terminal.error("smbprobe: \(isCancelled ? "Interrupted." : ProbeRunner.sentence(for: error))")
            return isCancelled ? 130 : 1
        }
    }

    private static func server(_ arguments: Arguments, environment: [String: String]) throws -> ProbeServer {
        var credentials = SMBCredentials.guest
        if !arguments.guest {
            let password = try environment["SMB_PASSWORD"] ?? Terminal.askForPassword()
            credentials = SMBCredentials(user: arguments.user, password: password, domain: arguments.domain)
        }
        let log = arguments.verbose
            ? SMBLog(minimumLevel: .debug) { level, message in Terminal.error("\(level) \(message)") }
            : .disabled
        return ProbeServer(host: arguments.host, port: arguments.port, credentials: credentials, log: log)
    }

    private static func perform(_ arguments: Arguments, on server: ProbeServer) async throws -> Int32 {
        switch arguments.command {
        case .help, .report, .discover: return 0
        case .bench(let path): return try await bench(SMBPath(path), arguments, on: server)
        case .shares: try await withClient(server, arguments) { try await shares($0) }
        case .list(let path):
            let path = try SMBPath(path)
            try await withClient(server, arguments) { try await list(path, $0) }
        case .stat(let path):
            let path = try SMBPath(path)
            try await withClient(server, arguments) { try await stat(path, $0) }
        case .get(let path):
            let path = try SMBPath(path)
            try await withClient(server, arguments) { client in
                try await download(path, to: arguments.output, replacing: arguments.force, client)
            }
        }
        return 0
    }

    private static func withClient(
        _ server: ProbeServer, _ arguments: Arguments, _ body: (SMBClient) async throws -> Void
    ) async throws {
        var configuration = SMBConfiguration()
        if arguments.encrypt { configuration.encryption = .required }
        let client = SMBClient(
            host: server.host, port: server.port, credentials: server.credentials,
            configuration: configuration, pool: SMBConnectionPool(log: server.log)
        )
        defer { client.close() }
        try await body(client)
    }

    /// Cancels the work on Ctrl-C, so that it can clean up. A second one ends
    /// the process.
    private static func untilInterrupted(
        _ work: @escaping @Sendable () async throws -> Int32
    ) async throws -> Int32 {
        let task = Task { try await work() }
        let sources = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                signal(number, SIG_DFL)
                task.cancel()
            }
            source.activate()
            return source
        }
        defer { for source in sources { source.cancel() } }
        return try await task.value
    }
}
