import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("What a connection agreed on", .timeLimit(.minutes(2)))
struct SMBNegotiationTests {
    @Test(
        "a dialect is written as its version number",
        arguments: [(0x0202, "2.0.2"), (0x0210, "2.1"), (0x0300, "3.0"), (0x0302, "3.0.2"), (0x0311, "3.1.1")]
    )
    func dialects(dialect: Int, version: String) {
        let line = SMBContext.negotiation(
            dialect: UInt16(dialect), encrypted: false, maximumRead: 65_536, roundTripMilliseconds: nil
        )
        #expect(line == "dialect=\(version) encrypted=no maxRead=65536")
    }

    @Test("encryption and a known round trip are named")
    func facts() {
        let line = SMBContext.negotiation(
            dialect: 0x0311, encrypted: true, maximumRead: 8 << 20, roundTripMilliseconds: 12
        )
        #expect(line == "dialect=3.1.1 encrypted=yes maxRead=8388608 rttMs=12")
    }

    @Test("both kinds of connection say what they agreed on, and nothing private", .needsFakeServer)
    func connectedLines() async throws {
        let server = try await FakeServer.start(arguments: ["--max-read", "1048576"])
        defer { server.stop() }
        let lines = Notes<String>()
        let client = server.client(log: SMBLog { _, message in lines.add(message) })
        defer { client.close() }

        let file = try await client.open("privateshare/privatename.mov")
        try await file.expectContent(at: 0, count: 100)
        _ = try await client.item(at: file.path)

        for prefix in ["[SMB-METADATA] connected conn=", "[SMB-MEDIA] connected conn="] {
            let line = try #require(lines.all.first { $0.hasPrefix(prefix) }, "no line starts with \(prefix)")
            #expect(line.contains(" elapsedMs="))
            #expect(line.contains(" dialect=2.1 encrypted=no maxRead=1048576 rttMs="))
        }
        for secret in ["privateshare", "privatename", "127.0.0.1", "someone", "secret"] {
            #expect(!lines.all.contains { $0.contains(secret) }, "a log line holds \(secret)")
        }
    }
}
