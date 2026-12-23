import Foundation
import TrimlySMBKit

/// `discover`: unlike the other commands, it prints names and addresses, since
/// finding them out is what it is for.
extension SMBProbe {
    static func discover(_ arguments: Arguments) async throws -> Int32 {
        let log = arguments.verbose
            ? SMBLog(minimumLevel: .debug) { level, message in Terminal.error("\(level) \(message)") }
            : .disabled
        let browser = SMBServerBrowser(scansSubnet: arguments.scansSubnet, log: log)
        let found = try await latest(of: browser.results, after: .seconds(arguments.seconds))
        if arguments.json {
            print(try json(found))
        } else {
            for line in lines(found) { print(line) }
        }
        if let refusal = found.refusal {
            Terminal.error("smbprobe: The system refuses to browse: \(refusal)")
            return 1
        }
        if found.servers.isEmpty { Terminal.error("No servers found.") }
        return 0
    }

    /// Reads `results` for `duration`, and gives the list as it then is.
    static func latest<Results: AsyncSequence<SMBServerBrowser.Found, Never> & Sendable>(
        of results: Results, after duration: Duration
    ) async throws -> SMBServerBrowser.Found {
        let reading = Task {
            var latest = SMBServerBrowser.Found(servers: [])
            for await found in results {
                latest = found
                Terminal.progress("\(found.servers.count) found…")
            }
            return latest
        }
        defer {
            reading.cancel()
            Terminal.endProgress()
        }
        try await Task.sleep(for: duration)
        reading.cancel()
        return await reading.value
    }

    static func lines(_ found: SMBServerBrowser.Found) -> [String] {
        let rows = found.servers.map { server in
            (
                name: Terminal.printable(server.name),
                endpoint: Terminal.printable(server.port.map { "\(server.host):\($0)" } ?? server.host),
                address: Terminal.printable(server.address ?? "-")
            )
        }
        let names = rows.map(\.name.count).max() ?? 0
        let endpoints = rows.map(\.endpoint.count).max() ?? 0
        return rows.map { row in
            row.name.padding(toLength: names + 2, withPad: " ", startingAt: 0)
                + row.endpoint.padding(toLength: endpoints + 2, withPad: " ", startingAt: 0)
                + row.address
        }
    }

    private struct Listing: Encodable {
        struct Server: Encodable {
            let name: String
            let host: String
            let port: UInt16?
            let address: String?
        }

        let servers: [Server]
        let refusal: String?
    }

    static func json(_ found: SMBServerBrowser.Found) throws -> String {
        let listing = Listing(
            servers: found.servers.map {
                .init(name: $0.name, host: $0.host, port: $0.port, address: $0.address)
            },
            refusal: found.refusal
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(listing), as: UTF8.self)
    }
}
