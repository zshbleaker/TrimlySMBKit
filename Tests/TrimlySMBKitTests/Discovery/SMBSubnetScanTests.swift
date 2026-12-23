import Synchronization
import Testing
@testable import TrimlySMBKit

@Suite("The scan of the subnet", .timeLimit(.minutes(2)))
struct SMBSubnetScanTests {
    @Test("the candidates are the other hosts of the subnet, without its ends")
    func subnet() {
        let hosts = SMBSubnetScan.candidates(address: 0xc0a80157, netmask: 0xffffff00)
        #expect(hosts.contains("192.168.1.89"))
        #expect(!hosts.contains("192.168.1.87"))
        #expect(!hosts.contains("192.168.1.0"))
        #expect(!hosts.contains("192.168.1.255"))
        #expect(hosts.count == 253)
    }

    @Test("the mask is respected, and anything larger than a /22 is cut to the /24")
    func subnetLimits() {
        let small = SMBSubnetScan.candidates(address: 0xc0a80189, netmask: 0xffffff80)
        #expect(small.count == 125)
        #expect(!small.contains("192.168.1.89"))
        #expect(small.contains("192.168.1.138"))
        #expect(SMBSubnetScan.candidates(address: 0x0a140157, netmask: 0xfffffc00).count == 1_021)
        let large = SMBSubnetScan.candidates(address: 0x0a140157, netmask: 0xffff0000)
        #expect(large.count == 253)
        #expect(large.contains("10.20.1.89"))
    }

    @Test("a mask or address with nobody to ask gives no candidates")
    func noCandidates() {
        #expect(SMBSubnetScan.candidates(address: 0xc0a80157, netmask: 0xfffffffe).isEmpty)
        #expect(SMBSubnetScan.candidates(address: 0xc0a80157, netmask: 0).isEmpty)
        #expect(SMBSubnetScan.candidates(address: 0xc0a80157, netmask: 0xffff00ff).isEmpty)
        #expect(SMBSubnetScan.candidates(address: 0x7f000001, netmask: 0xff000000).isEmpty)
    }

    @Test("the first sweep starts at once, every later one after the same long pause")
    func schedule() {
        #expect(SMBSubnetScan.delay(beforeSweep: 0) == .zero)
        #expect(SMBSubnetScan.delay(beforeSweep: 1) == .seconds(180))
        #expect(SMBSubnetScan.delay(beforeSweep: 50) == .seconds(180))
    }

    private static func server(_ address: String) -> SMBServer {
        SMBServer(id: "smb-\(address)", name: address, host: address, port: 445, address: address)
    }

    @Test("a sweep tells each new host once, then who answered, and waits for the next")
    func sweeps() async throws {
        let present = Mutex<Set<String>>(["a", "b"])
        let pauses = Notes<Duration>()
        let (wake, waker) = AsyncStream<Void>.makeStream()
        let scan = SMBSubnetScan(
            targets: { ["a", "b", "c"] },
            server: { address in present.withLock { $0.contains(address) } ? Self.server(address) : nil },
            sleep: { pause in
                pauses.add(pause)
                for await _ in wake { return }
                throw CancellationError()
            }
        )
        var events = scan.events().makeAsyncIterator()
        struct Sweep: Equatable {
            var answered: Set<String> = []
            var seen: Set<String> = []
        }
        func sweep() async -> Sweep {
            var answered: Set<String> = []
            while let event = await events.next(isolation: #isolation) {
                switch event {
                case .answered(let server): #expect(answered.insert(server.host).inserted)
                case .swept(let seen): return Sweep(answered: answered, seen: seen)
                default: Issue.record("unexpected \(event)")
                }
            }
            return Sweep(answered: answered)
        }

        var result = await sweep()
        #expect(result == Sweep(answered: ["a", "b"], seen: ["a", "b"]))

        present.withLock { $0 = ["b"] }
        waker.yield()
        result = await sweep()
        #expect(result == Sweep(seen: ["b"]), "b was told before")

        present.withLock { $0 = ["a", "b"] }
        waker.yield()
        result = await sweep()
        #expect(result == Sweep(answered: ["a"], seen: ["a", "b"]), "a is new again after it was gone")
        #expect(pauses.all.prefix(2) == [.seconds(180), .seconds(180)])
    }

    @Test("32 addresses are asked at a time, and no more")
    func probesAtOnce() async throws {
        let asked = Notes<String>()
        let open = Mutex(false)
        let scan = SMBSubnetScan(
            targets: { (0..<100).map(String.init) },
            server: { address in
                asked.add(address)
                try? await waitUntil { open.withLock { $0 } }
                return nil
            },
            sleep: { _ in throw CancellationError() }
        )
        let task = Task {
            var seen: [SMBDiscoveryEvent] = []
            for await event in scan.events() { seen.append(event) }
            return seen
        }
        try await waitUntil { asked.all.count == 32 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(asked.all.count == 32)
        open.withLock { $0 = true }
        #expect(await task.value == [.swept([])])
        #expect(asked.all.count == 100)
    }

    @Test("ending the scan cancels what it was asking")
    func cancellation() async throws {
        let asked = Notes<String>()
        let ended = Notes<String>()
        let scan = SMBSubnetScan(
            targets: { ["a"] },
            server: { address in
                asked.add(address)
                try? await Task.sleep(for: .seconds(600))
                ended.add(address)
                return nil
            },
            sleep: { _ in }
        )
        let task = Task { for await _ in scan.events() {} }
        try await waitUntil { !asked.all.isEmpty }
        task.cancel()
        try await waitUntil { !ended.all.isEmpty }
    }

    @Test("a checked host name replaces the address, the NetBIOS name is what people see")
    func checkedHostName() async {
        let tried = Notes<String>()
        let server = await SMBSubnetScan.server(
            at: "192.168.1.89",
            netBIOSName: { _ in "HOME" },
            reaches: { host, address in
                tried.add("\(host) \(address)")
                return host == "home"
            }
        )
        #expect(tried.all == ["home.local 192.168.1.89", "home 192.168.1.89"])
        #expect(server == SMBServer(
            id: "smb-192.168.1.89", name: "HOME", host: "home", port: 445, address: "192.168.1.89"
        ))
    }

    @Test("without a checked host name the address is what to connect to")
    func uncheckedHostName() async {
        let named = await SMBSubnetScan.server(
            at: "192.168.1.89", netBIOSName: { _ in "HOME" }, reaches: { _, _ in false }
        )
        #expect(named.name == "HOME" && named.host == "192.168.1.89")
        let nameless = await SMBSubnetScan.server(
            at: "192.168.1.89", netBIOSName: { _ in nil }, reaches: { _, _ in true }
        )
        #expect(nameless.name == "192.168.1.89" && nameless.host == "192.168.1.89")
    }
}
