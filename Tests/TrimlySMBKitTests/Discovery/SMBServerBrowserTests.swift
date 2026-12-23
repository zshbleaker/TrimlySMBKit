import Testing
@testable import TrimlySMBKit

@Suite("Looking for servers", .timeLimit(.minutes(2)))
struct SMBServerBrowserTests {
    private static func server(_ address: String) -> SMBServer {
        SMBServer(id: "smb-\(address)", name: address, host: address, port: 445, address: address)
    }

    /// A source the test tells what to say, and that notes being started and ended.
    private final class Source: Sendable {
        let started = Notes<AsyncStream<SMBDiscoveryEvent>.Continuation>()
        let ended = Notes<Int>()

        var source: SMBDiscoverySource {
            { [started, ended] in
                AsyncStream { continuation in
                    let number = started.all.count
                    continuation.onTermination = { _ in ended.add(number) }
                    started.add(continuation)
                }
            }
        }

        func say(_ event: SMBDiscoveryEvent, to search: Int = 0) { started.all[search].yield(event) }
    }

    @Test("each result is the whole list, from all sources")
    func results() async throws {
        let announcing = Source()
        let scanning = Source()
        let browser = SMBServerBrowser(sources: [announcing.source, scanning.source])
        var results = browser.results.makeAsyncIterator()
        try await waitUntil { announcing.started.all.count == 1 && scanning.started.all.count == 1 }

        scanning.say(.answered(Self.server("192.168.1.89")))
        #expect(await results.next(isolation: #isolation)?.servers.map(\.host) == ["192.168.1.89"])
        announcing.say(.announced([Self.server("192.168.1.90")]))
        #expect(await results.next(isolation: #isolation)?.servers.map(\.host) == ["192.168.1.89", "192.168.1.90"])
        scanning.say(.swept([]))
        #expect(await results.next(isolation: #isolation)?.servers.map(\.host) == ["192.168.1.90"])
    }

    @Test("a refusal to browse reaches the loop")
    func refusal() async throws {
        let source = Source()
        var results = SMBServerBrowser(sources: [source.source]).results.makeAsyncIterator()
        try await waitUntil { !source.started.all.isEmpty }
        source.say(.refused("Not allowed"))
        #expect(await results.next(isolation: #isolation) == .init(servers: [], refusal: "Not allowed"))
    }

    @Test("nothing is searched before a loop, and each loop searches for itself")
    func loops() async throws {
        let source = Source()
        let results = SMBServerBrowser(sources: [source.source]).results
        #expect(source.started.all.isEmpty)
        let first = results.makeAsyncIterator()
        let second = results.makeAsyncIterator()
        try await waitUntil { source.started.all.count == 2 }
        withExtendedLifetime((first, second)) {}
    }

    @Test("leaving the loop ends the search")
    func leaving() async throws {
        let source = Source()
        let browser = SMBServerBrowser(sources: [source.source])
        let task = Task { () -> SMBServerBrowser.Found? in
            for await found in browser.results { return found }
            return nil
        }
        try await waitUntil { !source.started.all.isEmpty }
        source.say(.answered(Self.server("192.168.1.89")))
        #expect(await task.value?.servers.count == 1)
        try await waitUntil { source.ended.all == [0] }
    }

    @Test("cancelling the loop's task ends the loop and the search")
    func cancellation() async throws {
        let source = Source()
        let browser = SMBServerBrowser(sources: [source.source])
        let task = Task { for await _ in browser.results {} }
        try await waitUntil { !source.started.all.isEmpty }
        task.cancel()
        await task.value
        try await waitUntil { source.ended.all == [0] }
    }

    @Test("the scan can be left out")
    func options() {
        #expect(SMBServerBrowser().scansSubnet)
        #expect(SMBServerBrowser().sources.count == 2)
        #expect(SMBServerBrowser(scansSubnet: false).sources.count == 1)
    }
}
