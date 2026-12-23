import SMBProbeCore
import Testing
@testable import smbprobe

@Suite("The command line")
struct ArgumentsTests {
    private let environment = ["SMB_HOST": "server", "SMB_USER": "somebody"]

    private func parse(_ words: String, environment: [String: String]? = nil) throws(UsageError) -> Arguments {
        try Arguments.parse(words.split(separator: " ").map(String.init), environment: environment ?? self.environment)
    }

    private func error(_ words: String, environment: [String: String]? = nil) -> String? {
        do {
            _ = try parse(words, environment: environment)
            return nil
        } catch {
            return error.message
        }
    }

    @Test("host and user come from the environment, and options override them")
    func environmentAndOptions() throws {
        let plain = try parse("shares")
        #expect(plain.command == .shares)
        #expect(plain.host == "server" && plain.user == "somebody" && plain.port == 445)

        let options = try parse("--host other ls Movies/a --user=me --port 1445 --domain WORK --encrypt --verbose")
        #expect(options.command == .list("Movies/a"))
        #expect(options.host == "other" && options.user == "me" && options.port == 1445)
        #expect(options.domain == "WORK" && options.encrypt && options.verbose)
    }

    @Test("each command takes what it needs")
    func commands() throws {
        #expect(try parse("stat Movies/a.mov").command == .stat("Movies/a.mov"))
        let get = try parse("get Movies/a.mov -o b.mov --force")
        #expect(get.command == .get("Movies/a.mov") && get.output == "b.mov" && get.force)
        #expect(try parse("report a.json lan=b.json", environment: [:]).command == .report(["a.json", "lan=b.json"]))
    }

    @Test("bench takes a time, scenarios, a bit rate and an earlier result")
    func bench() throws {
        let defaults = try parse("bench Movies/a.mov")
        #expect(defaults.seconds == 10 && defaults.bitrate == 100 && !defaults.json)
        #expect(defaults.scenarios == ProbeScenario.allCases)

        let chosen = try parse(
            "bench Movies/a.mov --seconds 2.5 --scenarios seek,connect,seek --bitrate=40 --json --compare old.json"
        )
        #expect(chosen.seconds == 2.5 && chosen.bitrate == 40 && chosen.json && chosen.compare == "old.json")
        #expect(chosen.scenarios == [.connect, .seek])
    }

    @Test("discover needs no server, and takes a time, --json and --no-scan")
    func discover() throws {
        let defaults = try parse("discover", environment: [:])
        #expect(defaults.command == .discover && defaults.seconds == 15 && defaults.scansSubnet && !defaults.json)
        let chosen = try parse("discover --seconds 3 --no-scan --json", environment: [:])
        #expect(chosen.seconds == 3 && !chosen.scansSubnet && chosen.json)
    }

    @Test("a path may begin with a dash after --")
    func endOfOptions() throws {
        #expect(try parse("stat -- -share/file").command == .stat("-share/file"))
    }

    @Test("help needs no server", arguments: ["", "help", "--help", "-h", "bench a --help"])
    func help(words: String) throws {
        #expect(try parse(words, environment: [:]).command == .help)
    }

    @Test(
        "what cannot run is refused",
        arguments: [
            ("shares extra", "shares takes no PATH."),
            ("ls", "ls takes one PATH."),
            ("ls a b", "ls takes one PATH."),
            ("fetch a", "Unknown command. See smbprobe --help."),
            ("shares --force", "--force is only for get."),
            ("get a --seconds 3", "--seconds is only for bench and discover."),
            ("ls a --json", "--json is only for bench, report and discover."),
            ("shares --no-scan", "--no-scan is only for discover."),
            ("discover Movies", "discover takes no PATH."),
            ("ls a -o b", "--output is only for get."),
            ("shares --port 0", "--port needs a number from 1 to 65535."),
            ("shares --port 65536", "--port needs a number from 1 to 65535."),
            ("bench a --seconds 0", "--seconds needs a number above 0."),
            ("bench a --seconds nan", "--seconds needs a number above 0."),
            ("bench a --seconds 4000", "--seconds is 3600 at most."),
            ("bench a --bitrate -1", "--bitrate needs a number above 0."),
            ("bench a --scenarios seek,nothing", "The scenarios are connect, sequential, random, seek, mixed, files, playback."),
            ("bench a --scenarios ,", "--scenarios needs at least one name."),
            ("shares --host", "--host needs a value."),
            ("shares --json=yes", "--json takes no value."),
            ("shares --guest --user me", "--guest signs in without --user and --domain."),
            ("report", "report takes one FILE or more."),
            ("--verbose", "A command is missing."),
        ]
    )
    func refused(words: String, message: String) {
        #expect(error(words) == message)
    }

    @Test("a server and a user have to be named")
    func missing() throws {
        #expect(error("shares", environment: [:]) == "Name the server with --host or SMB_HOST.")
        #expect(error("shares", environment: ["SMB_HOST": "server"])
            == "Name the user with --user or SMB_USER, or sign in with --guest.")
        #expect(try parse("shares --guest", environment: ["SMB_HOST": "server"]).guest)
        // The user of the environment does not stand in the way of --guest.
        #expect(try parse("shares --guest").guest)
    }

    @Test(
        "a password is never taken from the command line, nor repeated",
        arguments: [
            "shares --password hunter2", "shares --password=hunter2", "shares --pass=hunter2",
            "shares -phunter2", "shares hunter2", "ls a hunter2",
        ]
    )
    func password(words: String) throws {
        let message = try #require(error(words))
        #expect(!message.contains("hunter2"))
    }
}
