/// Finds the SMB servers on the local network.
///
///     for await found in SMBServerBrowser().results {
///         show(found.servers)
///     }
///
/// A search starts with the loop and ends with it: leaving the loop, or
/// cancelling the task it runs in, closes every socket and stops every timer and
/// task. Nothing is signed in to.
///
/// Two ways of looking run side by side, and their finds are merged into one
/// entry per machine:
///
/// - Bonjour, for the `_smb._tcp` services announced in `local.`.
/// - For servers that announce nothing, as Windows does: **a connection attempt
///   to port 445 of every other address of the local subnet** (a /22 at most,
///   otherwise the /24 around the device), followed by a NetBIOS name query to
///   those that answer. This happens at once and then every three minutes.
///   Turn it off with `scansSubnet` where probing a network is not welcome.
///
/// An app has to say in its `Info.plist` what it uses the local network for
/// (`NSLocalNetworkUsageDescription`) and list `_smb._tcp` in
/// `NSBonjourServices`; without them the system refuses, on iOS, tvOS,
/// visionOS and macOS alike.
public struct SMBServerBrowser: Sendable {
    /// Everything a search knows at one moment.
    public struct Found: Equatable, Sendable {
        /// One entry per machine, sorted by name.
        public var servers: [SMBServer]
        /// The system's own words for why nothing can be found: it refuses to
        /// browse, and nothing has turned up otherwise. `nil` in all other cases.
        public var refusal: String?

        public init(servers: [SMBServer], refusal: String? = nil) {
            self.servers = servers
            self.refusal = refusal
        }
    }

    /// The results of a search: the whole list, anew whenever it changes. A
    /// loop that falls behind gets the latest one only. It does not end on its
    /// own.
    public struct Results: AsyncSequence, Sendable {
        public typealias Element = Found
        public typealias Failure = Never

        fileprivate let sources: [SMBDiscoverySource]

        public struct Iterator: AsyncIteratorProtocol {
            fileprivate let search: Search
            fileprivate var base: AsyncStream<Found>.Iterator

            public mutating func next() async -> Found? {
                await next(isolation: #isolation)
            }

            public mutating func next(isolation actor: isolated (any Actor)?) async -> Found? {
                await base.next(isolation: actor)
            }
        }

        /// Starts a search of its own, which lasts as long as the iterator.
        public func makeAsyncIterator() -> Iterator {
            let (stream, continuation) = AsyncStream.makeStream(of: Found.self, bufferingPolicy: .bufferingNewest(1))
            let task = Task { [sources] in
                await Self.search(sources, into: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
            return Iterator(search: Search(task: task), base: stream.makeAsyncIterator())
        }

        private static func search(
            _ sources: [SMBDiscoverySource], into continuation: AsyncStream<Found>.Continuation
        ) async {
            let merger = Merger(continuation)
            await withTaskGroup(of: Void.self) { group in
                for source in sources {
                    group.addTask {
                        for await event in source() { await merger.take(event) }
                    }
                }
            }
        }
    }

    /// Ends the search when the loop lets go of its iterator. A stream alone
    /// would not notice a `break`: the task that feeds it keeps it alive.
    fileprivate final class Search: Sendable {
        private let task: Task<Void, Never>
        init(task: Task<Void, Never>) { self.task = task }
        deinit { task.cancel() }
    }

    private actor Merger {
        private var list = SMBServerList()
        private let continuation: AsyncStream<Found>.Continuation

        init(_ continuation: AsyncStream<Found>.Continuation) {
            self.continuation = continuation
        }

        func take(_ event: SMBDiscoveryEvent) {
            if let found = list.take(event) { continuation.yield(found) }
        }
    }

    /// Whether addresses that announce nothing are looked for.
    public let scansSubnet: Bool
    let sources: [SMBDiscoverySource]

    /// - Parameters:
    ///   - scansSubnet: also try port 445 on every address of the subnet, to
    ///     find servers that do not announce themselves.
    ///   - log: where to note what the search does. It never names a server.
    public init(scansSubnet: Bool = true, log: SMBLog = .system) {
        var sources: [SMBDiscoverySource] = [
            { SMBBonjour.events(from: SMBBonjour.updates(log: log), resolve: SMBBonjour.resolve) }
        ]
        if scansSubnet {
            sources.append { SMBSubnetScan(log: log).events() }
        }
        self.scansSubnet = scansSubnet
        self.sources = sources
    }

    /// For tests: searches with what it is given instead of the network.
    init(sources: [SMBDiscoverySource]) {
        scansSubnet = false
        self.sources = sources
    }

    /// Each loop over this searches for itself, from the start.
    public var results: Results { Results(sources: sources) }
}

/// What one way of looking reports.
enum SMBDiscoveryEvent: Equatable, Sendable {
    /// All servers that are announced now.
    case announced([SMBServer])
    /// The system refuses to browse, in its words; `nil` once it does again.
    case refused(String?)
    /// The scan found a server, or learned more about one.
    case answered(SMBServer)
    /// The scan has been through the subnet once: these addresses answered.
    case swept(Set<String>)
}

/// Starts one way of looking. It stops when the stream is no longer read.
typealias SMBDiscoverySource = @Sendable () -> AsyncStream<SMBDiscoveryEvent>
