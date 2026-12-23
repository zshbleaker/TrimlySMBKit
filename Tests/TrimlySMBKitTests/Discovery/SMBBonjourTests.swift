import Network
import Synchronization
import Testing
@testable import TrimlySMBKit

@Suite("Announced servers", .timeLimit(.minutes(2)))
struct SMBBonjourTests {
    private static func service(_ name: String) -> NWEndpoint {
        .service(name: name, type: "_smb._tcp", domain: "local.", interface: nil)
    }

    private static func name(of endpoint: NWEndpoint) -> String {
        guard case .service(let name, _, _, _) = endpoint else { return "" }
        return name
    }

    private func events(
        _ updates: [SMBBonjourUpdate],
        resolve: @escaping @Sendable (NWEndpoint) async -> (host: String, port: UInt16)?
    ) async -> [SMBDiscoveryEvent] {
        let stream = AsyncStream<SMBBonjourUpdate> { continuation in
            for update in updates { continuation.yield(update) }
            continuation.finish()
        }
        var events: [SMBDiscoveryEvent] = []
        for await event in SMBBonjour.events(from: stream, resolve: resolve) { events.append(event) }
        return events
    }

    @Test("a service is named as announced, and has the host, port and address it resolved to")
    func resolved() async {
        let events = await events([.services([Self.service("Home NAS"), Self.service("Den PC")])]) { endpoint in
            Self.name(of: endpoint) == "Home NAS" ? ("192.168.1.20", 445) : ("den.lan", 1445)
        }
        #expect(events == [.announced([
            SMBServer(id: "_smb._tcp-Den PC", name: "Den PC", host: "den.lan", port: 1445, address: "den.lan"),
            SMBServer(
                id: "_smb._tcp-Home NAS", name: "Home NAS", host: "home-nas.local", port: 445,
                address: "192.168.1.20"
            ),
        ])])
    }

    @Test("a service that does not resolve keeps its name, without port or address")
    func unresolved() async {
        let events = await events([.services([Self.service("Home NAS")])]) { _ in nil }
        #expect(events == [.announced([
            SMBServer(id: "_smb._tcp-Home NAS", name: "Home NAS", host: "home-nas.local")
        ])])
    }

    @Test("a slow answer never replaces that of a newer announcement")
    func newestWins() async throws {
        let open = Mutex(false)
        let (updates, continuation) = AsyncStream<SMBBonjourUpdate>.makeStream()
        let events = SMBBonjour.events(from: updates) { endpoint in
            if Self.name(of: endpoint) == "Slow" { try? await waitUntil { open.withLock { $0 } } }
            return nil
        }
        continuation.yield(.services([Self.service("Slow")]))
        continuation.yield(.services([Self.service("Fast")]))
        var iterator = events.makeAsyncIterator()
        let first = await iterator.next(isolation: #isolation)
        open.withLock { $0 = true }
        continuation.finish()
        #expect(first == .announced([SMBServer(id: "_smb._tcp-Fast", name: "Fast", host: "fast.local")]))
        #expect(await iterator.next(isolation: #isolation) == nil)
    }

    @Test("what the system says when it refuses to browse is passed on, and that it stopped")
    func refusals() async {
        let events = await events([.refused("Not allowed"), .refused(nil)]) { _ in nil }
        #expect(events == [.refused("Not allowed"), .refused(nil)])
    }

    @Test("ending the search stops the browser and the resolving")
    func cancellation() async throws {
        let asked = Notes<String>()
        let ended = Notes<String>()
        let (updates, continuation) = AsyncStream<SMBBonjourUpdate>.makeStream()
        continuation.onTermination = { _ in ended.add("browser") }
        let events = SMBBonjour.events(from: updates) { _ in
            asked.add("resolve")
            try? await Task.sleep(for: .seconds(600))
            ended.add("resolve")
            return nil
        }
        let task = Task { for await _ in events {} }
        continuation.yield(.services([Self.service("Home NAS")]))
        try await waitUntil { !asked.all.isEmpty }
        task.cancel()
        try await waitUntil { Set(ended.all) == ["browser", "resolve"] }
    }
}
