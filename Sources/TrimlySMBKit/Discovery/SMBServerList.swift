import Foundation

/// What a search has heard so far, and the list that makes of it.
struct SMBServerList {
    private var announced: [SMBServer] = []
    private var scanned: [SMBServer] = []
    private var refusal: String?
    private var last = SMBServerBrowser.Found(servers: [])

    /// Notes `event`, and gives the list if that changed it.
    mutating func take(_ event: SMBDiscoveryEvent) -> SMBServerBrowser.Found? {
        switch event {
        case .announced(let servers):
            announced = servers
        case .refused(let reason):
            refusal = reason
        case .answered(let server):
            // A machine that moved to another address keeps one entry.
            scanned.removeAll { $0.id == server.id || $0.host == server.host }
            scanned.append(server)
        case .swept(let addresses):
            scanned.removeAll { server in !(server.address.map(addresses.contains) ?? false) }
        }
        // An announced name is friendlier than what the scan finds out, so
        // those come first.
        let servers = Self.merged(announced + scanned)
        let found = SMBServerBrowser.Found(servers: servers, refusal: servers.isEmpty ? refusal : nil)
        guard found != last else { return nil }
        last = found
        return found
    }

    /// One entry per machine, sorted by name. Two are the same machine when they
    /// share an address or a name on the same port, directly or through a third.
    /// Addresses alone would show one NAS several times: as the link-local IPv6
    /// address Bonjour resolved, as the IPv4 one the scan found, and once for
    /// every interface it answers on.
    ///
    /// The earlier entry stands for the machine, unless a later one has a host
    /// name where the earlier has only an address: a name outlives a DHCP lease.
    static func merged(_ servers: [SMBServer]) -> [SMBServer] {
        var machines: [(keys: Set<String>, server: SMBServer)] = []
        for server in servers {
            var keys = keys(of: server)
            let same = machines.indices.filter { !machines[$0].keys.isDisjoint(with: keys) }
            guard let first = same.first else {
                machines.append((keys, server))
                continue
            }
            var chosen = machines[first].server
            for other in same.dropFirst().map({ machines[$0].server }) + [server]
            where !hasHostName(chosen) && hasHostName(other) {
                chosen = other
            }
            for index in same { keys.formUnion(machines[index].keys) }
            machines[first] = (keys, chosen)
            for index in same.dropFirst().reversed() { machines.remove(at: index) }
        }
        return machines.map(\.server).sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private static func keys(of server: SMBServer) -> Set<String> {
        let port = server.port ?? 445
        var keys: Set<String> = []
        for candidate in [server.address, server.host] {
            if let address = candidate.flatMap(SMBServerNames.normalizedAddress) {
                keys.insert("address:\(address):\(port)")
            }
        }
        // The name people see counts too: the scan learns the NetBIOS name and
        // Bonjour announces one, and both are the machine's name.
        for candidate in [server.host, server.name] {
            if let name = SMBServerNames.normalizedName(candidate) {
                keys.insert("name:\(name):\(port)")
            }
        }
        return keys
    }

    private static func hasHostName(_ server: SMBServer) -> Bool {
        SMBServerNames.normalizedAddress(server.host) == nil && !SMBServerNames.sanitized(server.host).isEmpty
    }
}
