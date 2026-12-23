import Darwin

/// Looks for servers that announce nothing, by trying every address of the
/// subnet.
struct SMBSubnetScan: Sendable {
    /// A sweep is up to a /22 of connection attempts, and a network rarely
    /// changes, so the next one is a while off. A server that wakes up still
    /// shows within this long, and an announced one at once.
    static let refreshInterval: Duration = .seconds(180)
    /// Bounds the sockets open at once, while finds still show right away.
    static let probesAtOnce = 32

    var targets: @Sendable () -> [String]
    /// The server at an address, `nil` when there is none.
    var server: @Sendable (String) async -> SMBServer?
    var sleep: @Sendable (Duration) async throws -> Void
    var log = SMBLog.disabled

    init(
        targets: @escaping @Sendable () -> [String],
        server: @escaping @Sendable (String) async -> SMBServer?,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.targets = targets
        self.server = server
        self.sleep = sleep
    }

    /// Scans the subnets this device is on.
    init(log: SMBLog) {
        self.init(
            targets: { Self.localCandidates() },
            server: { address in
                guard await SMBPortProbe.reaches(address), !Task.isCancelled else { return nil }
                return await Self.server(
                    at: address,
                    netBIOSName: { await SMBNetBIOS.name(of: $0) },
                    reaches: { await SMBPortProbe.reaches($0, expecting: $1) }
                )
            },
            sleep: { try await Task.sleep(for: $0) }
        )
        self.log = log
    }

    /// Wait before sweep number `index`, counted from 0.
    static func delay(beforeSweep index: Int) -> Duration {
        index == 0 ? .zero : refreshInterval
    }

    /// Sweeps until the stream is no longer read.
    func events() -> AsyncStream<SMBDiscoveryEvent> {
        AsyncStream { continuation in
            let task = Task {
                await run(into: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(into continuation: AsyncStream<SMBDiscoveryEvent>.Continuation) async {
        var found: [String: SMBServer] = [:]
        var sweep = 0
        while !Task.isCancelled {
            let pause = Self.delay(beforeSweep: sweep)
            if pause > .zero {
                do { try await sleep(pause) } catch { break }
            }
            let targets = targets()
            var seen: Set<String> = []
            await withTaskGroup(of: SMBServer?.self) { group in
                var waiting = targets.makeIterator()
                func enqueue() {
                    guard let address = waiting.next() else { return }
                    group.addTask { await server(address) }
                }
                for _ in 0..<Self.probesAtOnce where !Task.isCancelled { enqueue() }
                while let result = await group.next() {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    if let result, let address = result.address {
                        seen.insert(address)
                        if found[address] != result {
                            found[address] = result
                            continuation.yield(.answered(result))
                        }
                    }
                    enqueue()
                }
            }
            // A cancelled sweep is partial: who it did not reach has not vanished.
            guard !Task.isCancelled else { break }
            found = found.filter { seen.contains($0.key) }
            log.log(.debug, "discovery: swept \(targets.count) addresses, \(seen.count) answered")
            continuation.yield(.swept(seen))
            sweep += 1
        }
    }

    /// The entry for a server that answered at `address`. Its NetBIOS name is
    /// for people; a host name made of it replaces the address only once it is
    /// seen to lead there.
    static func server(
        at address: String,
        netBIOSName: (String) async -> String?,
        reaches: (_ host: String, _ address: String) async -> Bool
    ) async -> SMBServer {
        var server = SMBServer(id: "smb-\(address)", name: address, host: address, port: 445, address: address)
        guard !Task.isCancelled, let name = await netBIOSName(address) else { return server }
        server.name = name
        for candidate in SMBServerNames.candidateHostNames(name) {
            guard !Task.isCancelled else { break }
            if await reaches(candidate, address) {
                server.host = candidate
                break
            }
        }
        return server
    }

    /// The other hosts of the subnet an address is in, addresses as host-order
    /// numbers. A /22 at most, otherwise the /24 around the address, so that a
    /// large company network is not scanned whole.
    static func candidates(address: UInt32, netmask: UInt32) -> [String] {
        let inverse = ~netmask
        // A contiguous mask with room for others, on an address that is neither
        // loopback, unspecified nor multicast.
        guard netmask != 0, inverse & (inverse &+ 1) == 0, inverse > 1,
              address >> 24 != 127, address >> 24 != 0, address >> 28 < 14 else { return [] }
        let mask = inverse > 1023 ? UInt32(0xffffff00) : netmask
        let network = address & mask
        let broadcast = network | ~mask
        return ((network + 1)..<broadcast).filter { $0 != address }.map(text)
    }

    private static func text(_ address: UInt32) -> String {
        "\(address >> 24).\((address >> 16) & 255).\((address >> 8) & 255).\(address & 255)"
    }

    /// The candidates of every broadcast interface that is up, without the
    /// addresses of this device.
    static func localCandidates() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var targets: Set<String> = []
        var own: Set<String> = []
        var current = interfaces
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let interface = item.pointee
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & IFF_BROADCAST != 0,
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let netmask = interface.ifa_netmask else { continue }
            let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee
            let mask = UnsafeRawPointer(netmask).assumingMemoryBound(to: sockaddr_in.self).pointee
            let value = UInt32(bigEndian: ip.sin_addr.s_addr)
            own.insert(text(value))
            targets.formUnion(candidates(address: value, netmask: UInt32(bigEndian: mask.sin_addr.s_addr)))
        }
        return targets.subtracting(own).sorted()
    }
}
