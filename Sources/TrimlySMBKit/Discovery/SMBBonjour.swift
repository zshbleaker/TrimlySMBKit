import Foundation
import Network

/// What the system's Bonjour browser says.
enum SMBBonjourUpdate: Sendable {
    case services([NWEndpoint])
    case refused(String?)
}

/// The servers that announce themselves.
enum SMBBonjour {
    typealias Resolved = (host: String, port: UInt16)

    /// Browses `_smb._tcp` in `local.` for as long as the stream is read.
    static func updates(log: SMBLog) -> AsyncStream<SMBBonjourUpdate> {
        AsyncStream { continuation in
            let parameters = NWParameters()
            parameters.includePeerToPeer = false
            // Multicast DNS only: without a domain the system also asks unicast
            // ones, which fails where the resolver rejects the query.
            let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: "local."), using: parameters)
            browser.stateUpdateHandler = { state in
                switch state {
                case .waiting(let error), .failed(let error):
                    log.log(.warning, "discovery: browsing refused: \(error)")
                    continuation.yield(.refused(error.localizedDescription))
                case .ready, .cancelled:
                    continuation.yield(.refused(nil))
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { results, _ in
                continuation.yield(.services(results.map(\.endpoint)))
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "TrimlySMBKit.bonjour"))
        }
    }

    /// Turns what the browser says into servers, resolving every service.
    static func events(
        from updates: AsyncStream<SMBBonjourUpdate>,
        resolve: @escaping @Sendable (NWEndpoint) async -> Resolved?
    ) -> AsyncStream<SMBDiscoveryEvent> {
        AsyncStream { continuation in
            let task = Task {
                let publisher = Publisher(continuation)
                await withDiscardingTaskGroup { group in
                    var number = 0
                    for await update in updates {
                        switch update {
                        case .refused(let reason):
                            continuation.yield(.refused(reason))
                        case .services(let endpoints):
                            number += 1
                            group.addTask { [number] in
                                var servers: [SMBServer] = []
                                for endpoint in endpoints {
                                    guard case .service = endpoint else { continue }
                                    let resolved = await resolve(endpoint)
                                    if Task.isCancelled { return }
                                    if let server = server(for: endpoint, resolved: resolved) {
                                        servers.append(server)
                                    }
                                }
                                // The browser's set has no order; a fixed one
                                // keeps the same entry for a machine.
                                await publisher.publish(servers.sorted { $0.id < $1.id }, number: number)
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Resolving takes as long as it takes, so an older announcement can finish
    /// after a newer one and must not replace it.
    private actor Publisher {
        private var published = 0
        private let continuation: AsyncStream<SMBDiscoveryEvent>.Continuation

        init(_ continuation: AsyncStream<SMBDiscoveryEvent>.Continuation) {
            self.continuation = continuation
        }

        func publish(_ servers: [SMBServer], number: Int) {
            guard number > published else { return }
            published = number
            continuation.yield(.announced(servers))
        }
    }

    static func server(for endpoint: NWEndpoint, resolved: Resolved?) -> SMBServer? {
        guard case .service(let name, let type, _, let interface) = endpoint else { return nil }
        let suffix = interface.map { "-\($0.index)" } ?? ""
        return SMBServer(
            id: "\(type)-\(name)\(suffix)",
            name: name,
            host: SMBServerNames.preferredHost(serviceName: name, resolved: resolved?.host),
            port: resolved?.port,
            address: resolved?.host
        )
    }

    /// The host and port behind a service, from a connection that is closed as
    /// soon as they are known.
    static func resolve(_ endpoint: NWEndpoint) async -> Resolved? {
        let connection = NWConnection(to: endpoint, using: .tcp)
        return await SMBNetworkQuestion.ask(over: connection, within: .milliseconds(2_500), otherwise: nil) {
            connection, answer in
            connection.stateUpdateHandler = { [weak connection] state in
                let resolved = address(of: connection?.currentPath?.remoteEndpoint)
                switch state {
                case .ready: answer(resolved)
                case .failed, .cancelled: answer(nil)
                default:
                    if let resolved { answer(resolved) }
                }
            }
            connection.pathUpdateHandler = { path in
                if let resolved = address(of: path.remoteEndpoint) { answer(resolved) }
            }
        }
    }

    private static func address(of endpoint: NWEndpoint?) -> Resolved? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let text = switch host {
        case .name(let name, _): name
        case .ipv4(let address): "\(address)"
        case .ipv6(let address): "\(address)"
        @unknown default: "\(host)"
        }
        return (SMBServerNames.sanitized(text), port.rawValue)
    }
}
