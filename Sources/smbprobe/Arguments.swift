import Foundation
import SMBProbeCore

/// A command line that cannot be run, and why. It never repeats a value, which
/// could be a password that ended up in the wrong place.
struct UsageError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// The command line and the environment, parsed. There is no argument for the
/// password on purpose.
struct Arguments: Equatable {
    enum Command: Equatable {
        case help
        case shares
        case list(String)
        case stat(String)
        case get(String)
        case bench(String)
        case report([String])
        case discover
    }

    var command = Command.help
    var host = ""
    var port: UInt16 = 445
    var user = ""
    var domain = ""
    var guest = false
    var encrypt = false
    var verbose = false
    var seconds = 10.0
    var scenarios = ProbeScenario.allCases
    /// Mbit/s.
    var bitrate = 100.0
    var json = false
    var output: String?
    var force = false
    var compare: String?
    var scansSubnet = true

    static let usage = """
        Usage: smbprobe <command> [options]

        Commands:
          shares               List the server's shares.
          ls PATH              List a folder or share.
          stat PATH            Show one file, folder or share.
          get PATH [-o FILE]   Copy a file from the server.
          bench PATH           Measure how the server serves a file.
          report FILE...       Show saved results side by side, each as NAME=FILE or FILE.
          discover             Find the servers on the local network. Signs in nowhere.

        PATH starts with the share, as in Movies/2026/clip.mov.

        Server:
          --host NAME          Or SMB_HOST.
          --port NUMBER        445 by default.
          --user NAME          Or SMB_USER.
          --domain NAME
          --guest              Sign in as guest.
          --encrypt            Require encryption.
          --verbose            Write the library's log to standard error.

        The password is read from SMB_PASSWORD, or asked for. It is never an argument.

        get:
          -o, --output FILE    Where to write; the file's name by default.
          --force              Replace a file that is there.

        bench:
          --seconds NUMBER     How long each scenario measures, 10 by default.
          --scenarios A,B      Of \(ProbeScenario.allCases.map(\.rawValue).joined(separator: ", ")).
          --bitrate NUMBER     What playback consumes, in Mbit/s, 100 by default.
          --json               Print the results as JSON.
          --compare FILE       Show the change against an earlier --json result.

        report takes --compare FILE (a folder with NAME.json files when there are
        several reports) and --json.

        discover:
          --seconds NUMBER     How long to look, 15 by default: a sweep of a quiet
                               /24 takes about 12.
          --no-scan            Only what is announced; do not try every address of the subnet.
          --json               Print the servers as JSON.

        Two runs read the same places, so a server may answer the second one from
        its cache.
        """

    static func parse(_ arguments: [String], environment: [String: String]) throws(UsageError) -> Arguments {
        var result = Arguments()
        result.host = environment["SMB_HOST"] ?? ""
        result.user = environment["SMB_USER"] ?? ""
        var operands: [String] = []
        /// The options given, to tell which do not fit the command.
        var given: [String] = []
        var remaining = arguments[...]
        var optionsEnded = false

        while let argument = remaining.popFirst() {
            if optionsEnded || argument == "-" || !argument.hasPrefix("-") {
                operands.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            // `--name=value` as well as `--name value`.
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            var attached = parts.count > 1 ? String(parts[1]) : nil

            func value() throws(UsageError) -> String {
                if let value = attached {
                    attached = nil
                    return value
                }
                guard let value = remaining.popFirst() else { throw UsageError("\(name) needs a value.") }
                return value
            }
            func number() throws(UsageError) -> Double {
                guard let number = Double(try value()), number.isFinite, number > 0 else {
                    throw UsageError("\(name) needs a number above 0.")
                }
                return number
            }

            switch name {
            case "-h", "--help": return Arguments()
            case "--host": result.host = try value()
            case "--port":
                guard let port = UInt16(try value()), port > 0 else {
                    throw UsageError("--port needs a number from 1 to 65535.")
                }
                result.port = port
            case "--user": result.user = try value()
            case "--domain": result.domain = try value()
            case "--guest": result.guest = true
            case "--encrypt": result.encrypt = true
            case "--verbose": result.verbose = true
            case "--seconds":
                result.seconds = try number()
                guard result.seconds <= 3_600 else { throw UsageError("--seconds is 3600 at most.") }
            case "--bitrate": result.bitrate = try number()
            case "--scenarios": result.scenarios = try scenarios(try value())
            case "--json": result.json = true
            case "-o", "--output": result.output = try value()
            case "--force": result.force = true
            case "--compare": result.compare = try value()
            case "--no-scan": result.scansSubnet = false
            case "--password":
                throw UsageError("The password is read from SMB_PASSWORD or asked for, never taken as an argument.")
            default:
                throw UsageError("Unknown option \(name.hasPrefix("--") ? name : String(name.prefix(2))).")
            }
            guard attached == nil else { throw UsageError("\(name) takes no value.") }
            given.append(name == "-o" ? "--output" : name)
        }

        guard let command = operands.first else {
            guard given.isEmpty else { throw UsageError("A command is missing.") }
            return result
        }
        let rest = Array(operands.dropFirst())
        func path() throws(UsageError) -> String {
            guard rest.count == 1 else { throw UsageError("\(command) takes one PATH.") }
            return rest[0]
        }
        switch command {
        case "help": return Arguments()
        case "shares":
            guard rest.isEmpty else { throw UsageError("shares takes no PATH.") }
            result.command = .shares
        case "ls": result.command = .list(try path())
        case "stat": result.command = .stat(try path())
        case "get": result.command = .get(try path())
        case "bench": result.command = .bench(try path())
        case "discover":
            guard rest.isEmpty else { throw UsageError("discover takes no PATH.") }
            result.command = .discover
            // Long enough for one full sweep of the usual subnet.
            if !given.contains("--seconds") { result.seconds = 15 }
        case "report":
            guard !rest.isEmpty else { throw UsageError("report takes one FILE or more.") }
            result.command = .report(rest)
        default: throw UsageError("Unknown command. See smbprobe --help.")
        }

        try result.check(given, command: command)
        return result
    }

    private func check(_ given: [String], command: String) throws(UsageError) {
        let owners: [String: [String]] = [
            "--output": ["get"], "--force": ["get"],
            "--seconds": ["bench", "discover"], "--scenarios": ["bench"], "--bitrate": ["bench"],
            "--json": ["bench", "report", "discover"], "--compare": ["bench", "report"],
            "--no-scan": ["discover"],
        ]
        for option in given {
            if let commands = owners[option], !commands.contains(command) {
                let others = commands.dropLast().joined(separator: ", ")
                let names = others.isEmpty ? commands[0] : "\(others) and \(commands[commands.count - 1])"
                throw UsageError("\(option) is only for \(names).")
            }
        }
        switch self.command {
        case .report, .discover: return
        default: break
        }
        guard !host.isEmpty else { throw UsageError("Name the server with --host or SMB_HOST.") }
        if guest, given.contains("--user") || given.contains("--domain") {
            throw UsageError("--guest signs in without --user and --domain.")
        }
        guard guest || !user.isEmpty else {
            throw UsageError("Name the user with --user or SMB_USER, or sign in with --guest.")
        }
    }

    private static func scenarios(_ list: String) throws(UsageError) -> [ProbeScenario] {
        var chosen: [ProbeScenario] = []
        for name in list.split(separator: ",") {
            guard let scenario = ProbeScenario(rawValue: name.trimmingCharacters(in: .whitespaces)) else {
                let names = ProbeScenario.allCases.map(\.rawValue).joined(separator: ", ")
                throw UsageError("The scenarios are \(names).")
            }
            chosen.append(scenario)
        }
        guard !chosen.isEmpty else { throw UsageError("--scenarios needs at least one name.") }
        // In the order they run, each once.
        return ProbeScenario.allCases.filter(chosen.contains)
    }
}
