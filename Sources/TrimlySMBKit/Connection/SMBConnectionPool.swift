import Synchronization

/// The connections that read files, and what their clients have in common: how
/// many connections they may open to one server together, how long an idle one is
/// kept, and where they log. The last two hold for their connections for listings
/// and attributes as well.
///
/// Clients use ``shared`` unless they are given a pool of their own. They share
/// limits, never a login: two clients keep separate connections even when they
/// sign in to the same server as the same user.
///
/// ## How connections are used
///
/// All files a client has open on one share are read over one connection, many
/// reads at a time. Another share or another client gets another connection, up
/// to ``maximumConnectionsPerServer``. Beyond that they take turns: each keeps a
/// connection for 2 to 8 seconds while it has something to read, or for a quarter
/// of a second when it has not. A ``SMBPriority/playback`` read that waits cuts
/// short, after a quarter of a second, a turn that serves no player. A turn costs
/// a new login, so a limit below the number of shares that are read at the same
/// time is slow.
///
/// Two pools know nothing of each other. When nothing uses a pool any more, no
/// client and no file, its connections are closed.
public final class SMBConnectionPool: Sendable {
    /// The pool of every client that is not given another one.
    public static let shared = SMBConnectionPool()

    /// The most connections that read files from one server at the same time, at
    /// least 1. Listings and other metadata use connections of their own, which
    /// do not count.
    ///
    /// A server is a host as written and a port, so a server that is addressed by
    /// two names counts twice.
    public let maximumConnectionsPerServer: Int
    /// How long a connection that nothing uses is kept: one that reads files after
    /// its last file is closed, and one for listings and attributes after its last
    /// request. Each has its own time, whatever the others do.
    public let idleTimeout: Duration
    /// Where the clients of this pool write what they do.
    public let log: SMBLog

    private struct Server: Hashable {
        let host: String
        let port: UInt16

        init(_ login: SMBLogin) {
            host = login.host
            port = login.port
        }
    }

    private struct Member {
        let connection: SMBMediaConnection
        var load: SMBConnectionLoad
    }

    /// The lock also covers posting to a connection, so that none can leave with
    /// mail that has just been posted.
    private let members = Mutex<[Server: [Member]]>([:])

    public init(
        maximumConnectionsPerServer: Int = 4,
        idleTimeout: Duration = .seconds(45),
        log: SMBLog = .system
    ) {
        self.maximumConnectionsPerServer = max(maximumConnectionsPerServer, 1)
        self.idleTimeout = idleTimeout
        self.log = log
    }

    deinit {
        // Files and clients keep their pool, so nobody waits for these any more.
        for member in members.withLock({ $0.values.joined() }) { member.connection.end() }
    }

    // MARK: For files and clients

    /// Hands a read to the connection for its file, a new one if need be.
    func start(_ read: SMBRead) {
        let tree = read.file.tree
        do throws(SMBError) {
            let (connection, count) = try members.withLock { members throws(SMBError) in
                var list = members[Server(tree.login)] ?? []
                defer { members[Server(tree.login)] = list }
                let index = SMBConnectionLoad.index(
                    for: tree, among: list.map(\.load), limit: maximumConnectionsPerServer
                )
                if index == nil {
                    list.append(Member(connection: try SMBMediaConnection(), load: SMBConnectionLoad(trees: [])))
                }
                let chosen = index ?? list.count - 1
                list[chosen].load.trees.insert(tree)
                list[chosen].load.lastRequest = SMBClock.now
                list[chosen].connection.post(read)
                return (list[chosen].connection, index == nil ? list.count : nil)
            }
            if let count {
                log.log(.info, "[SMB-LANE] created lane=\(connection.label) lanes=\(count)")
                connection.start(for: self)
            }
            connection.wake()
        } catch {
            read.fail(error)
        }
    }

    /// Closes a file for good, also on the server if it is open there.
    func close(_ file: SMBMediaFile) {
        guard file.close() else { return }
        post(.close(file: file.id), to: file.tree.login)
    }

    /// Tells every connection to a login's server. Those it does not concern
    /// ignore it.
    func post(_ command: SMBMediaDriver.Command, to login: SMBLogin) {
        let connections = members.withLock { members in
            (members[Server(login)] ?? []).map { member in
                member.connection.post(command)
                return member.connection
            }
        }
        for connection in connections { connection.wake() }
    }

    // MARK: For connections

    /// Notes that nothing is going on on a connection that is for `tree`. One
    /// without a tree leaves the pool. Returns whether it is to stay.
    func settle(_ connection: SMBMediaConnection, for tree: SMBTree?) -> Bool {
        members.withLock { members in
            guard !connection.hasMail else { return true }
            for (server, list) in members {
                guard let index = list.firstIndex(where: { $0.connection === connection }) else { continue }
                if let tree {
                    members[server]?[index].load.trees = [tree]
                    return true
                }
                members[server]?.remove(at: index)
                if list.count == 1 { members[server] = nil }
                return false
            }
            return false
        }
    }

    /// Those that read files, or are about to.
    var connections: [SMBMediaConnection] { members.withLock { $0.values.joined().map(\.connection) } }
}
