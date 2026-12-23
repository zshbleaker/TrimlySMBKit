import Foundation
import Testing
import TrimlySMBKit
@testable import smbprobe

@Suite("discover", .timeLimit(.minutes(1)))
struct DiscoverTests {
    private let found = SMBServerBrowser.Found(servers: [
        SMBServer(id: "a", name: "Den PC", host: "den-pc.local", port: 445, address: "192.168.1.70"),
        SMBServer(id: "b", name: "Home\u{7}NAS", host: "home-nas.local"),
    ])

    @Test("each server is a line of name, host with port, and address, made safe for a terminal")
    func lines() {
        #expect(SMBProbe.lines(found) == [
            "Den PC    den-pc.local:445  192.168.1.70",
            "Home?NAS  home-nas.local    -",
        ])
        #expect(SMBProbe.lines(.init(servers: [])).isEmpty)
    }

    @Test("--json gives the servers, and the refusal when there is one")
    func json() throws {
        func object(_ found: SMBServerBrowser.Found) throws -> NSDictionary {
            let data = Data(try SMBProbe.json(found).utf8)
            return try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
        }
        #expect(try object(found) == [
            "servers": [
                ["name": "Den PC", "host": "den-pc.local", "port": 445, "address": "192.168.1.70"],
                ["name": "Home\u{7}NAS", "host": "home-nas.local"],
            ]
        ] as NSDictionary)
        #expect(try object(.init(servers: [], refusal: "Not allowed")) == [
            "servers": [], "refusal": "Not allowed",
        ] as NSDictionary)
    }

    @Test("the list as it is when the time is up is what is shown")
    func latest() async throws {
        let (results, continuation) = AsyncStream<SMBServerBrowser.Found>.makeStream()
        continuation.yield(.init(servers: []))
        continuation.yield(found)
        #expect(try await SMBProbe.latest(of: results, after: .milliseconds(200)) == found)
    }

    @Test("an interrupted search ends at once")
    func interrupted() async throws {
        let (results, _) = AsyncStream<SMBServerBrowser.Found>.makeStream()
        let task = Task { try await SMBProbe.latest(of: results, after: .seconds(600)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
