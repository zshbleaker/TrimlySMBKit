/// One login to one server.
///
/// ```swift
/// let client = SMBClient(host: "nas.local", credentials: SMBCredentials(user: "me", password: password))
/// for item in try await client.items(in: "Movies/2026") {
///     print(item.name, item.size)
/// }
/// let file = try await client.open("Movies/2026/clip.mov")
/// let header = try await file.read(0..<65_536)
/// ```
///
/// Making a client does not connect. Connections are opened when a request needs
/// them, kept for the next one, and replaced once when they turn out to be dead.
/// Two clients never share a connection, even with the same host and user.
///
/// ## Listings and attributes
///
/// ``shares(priority:)-(SMBPriority)``, ``items(in:priority:)-(_,SMBPriority)``
/// and ``item(at:priority:)-(_,SMBPriority)`` run one at a time for each client,
/// on connections that carry nothing else. Those that wait are taken by
/// ``SMBPriority``, in the order they came within one, and one that has waited
/// for 3 seconds goes first. A request that waits for its turn gives up with
/// ``SMBError/Code/timedOut`` when the server has been silent for
/// ``SMBConfiguration/connectTimeout`` and ``SMBConfiguration/requestTimeout``
/// together. Once it has its turn, the connect and the request have those limits
/// of their own.
///
/// ## Files
///
/// ``open(_:priority:)-(SMBPath,SMBPriority)`` opens a file on the server, whose
/// answer has its size. ``open(_:priority:)-(SMBItem,_)`` takes the size from an
/// item that is known, and leaves the server alone until the first read. Files
/// have connections of their own, which the client's ``SMBConnectionPool`` counts
/// and hands out. A listing that hangs does not hold up a file, nor the other way
/// round.
///
/// ## Cancellation
///
/// A listing or query whose task is cancelled throws ``SMBError/Code/cancelled``
/// at once. If it is already on its way, its exchange with the server is
/// finished in the background, which keeps the connection, and the next one
/// waits for that, for ``SMBConfiguration/requestTimeout`` at most. For reading,
/// see ``SMBFile/read(_:priority:)``.
///
/// ## Closing
///
/// ``close()`` ends everything for good, and so does releasing the client. An
/// ``SMBFile`` keeps its client, so a client whose files are in use stays.
public final class SMBClient: Sendable {
    private let login: SMBLogin
    let pool: SMBConnectionPool
    let metadata: SMBMetadata

    /// Makes a client without connecting. A `host` that cannot be one makes every
    /// request throw ``SMBError/Code/invalidHost``.
    ///
    /// - Parameters:
    ///   - host: A name or an address, without a scheme or port. An IPv6 address
    ///     may be written with or without brackets.
    ///   - port: 445, unless the server is set up differently.
    ///   - credentials: Whom to sign in as.
    ///   - configuration: Timeouts and encryption.
    ///   - pool: Where the connections for files come from, and where to log.
    public init(
        host: String,
        port: UInt16 = 445,
        credentials: SMBCredentials = .guest,
        configuration: SMBConfiguration = SMBConfiguration(),
        pool: SMBConnectionPool = .shared
    ) {
        self.pool = pool
        login = SMBLogin(
            host: host, port: port, credentials: credentials, configuration: configuration, log: pool.log
        )
        metadata = SMBMetadata(login, idleTimeout: pool.idleTimeout)
    }

    deinit { close() }

    // MARK: Asking the server

    /// The shares that hold files, in the server's order.
    ///
    /// Printers, pipes and administrative shares, among them all whose name ends
    /// in `$`, are left out. They can still be opened by their name.
    public func shares(priority: SMBPriority = .interactive) async throws(SMBError) -> [SMBShare] {
        try await shares { priority }
    }

    /// The same, with a priority that can change while the request waits.
    ///
    /// - Parameter priority: Called each time a waiting request is chosen, on any
    ///   thread. It must return quickly.
    public func shares(priority: @escaping @Sendable () -> SMBPriority) async throws(SMBError) -> [SMBShare] {
        try await metadata.run(on: SMBMetadata.controlShare, priority: priority) { metadata, isWanted throws(SMBError) in
            try metadata.perform(on: SMBMetadata.controlShare, while: isWanted) { connection throws(SMBError) in
                try metadata.shares(on: connection)
            }
        }
    }

    /// What a folder or a share holds, in the server's order. Sorting is up to
    /// the caller.
    ///
    /// `.` and `..` are left out, and so is a name that no ``SMBPath`` can hold.
    /// A symbolic link is listed as ``SMBItem/Kind/symbolicLink`` with its own
    /// size, not that of its target.
    public func items(
        in folder: SMBPath, priority: SMBPriority = .interactive
    ) async throws(SMBError) -> [SMBItem] {
        try await items(in: folder) { priority }
    }

    /// The same, with a priority that can change while the request waits.
    ///
    /// - Parameters:
    ///   - folder: The folder or share.
    ///   - priority: Called each time a waiting request is chosen, on any thread.
    ///     It must return quickly.
    public func items(
        in folder: SMBPath, priority: @escaping @Sendable () -> SMBPriority
    ) async throws(SMBError) -> [SMBItem] {
        try await metadata.run(on: folder.share, priority: priority) { metadata, isWanted throws(SMBError) in
            try metadata.perform(on: folder.share, while: isWanted) { connection throws(SMBError) in
                try metadata.items(in: folder, on: connection)
            }
        }
    }

    /// The attributes of a file, a folder or a share.
    ///
    /// The dates of a share are those of its top folder. A symbolic link is
    /// described itself, not its target.
    public func item(
        at path: SMBPath, priority: SMBPriority = .interactive
    ) async throws(SMBError) -> SMBItem {
        try await item(at: path) { priority }
    }

    /// The same, with a priority that can change while the request waits.
    ///
    /// - Parameters:
    ///   - path: The file, folder or share.
    ///   - priority: Called each time a waiting request is chosen, on any thread.
    ///     It must return quickly.
    public func item(
        at path: SMBPath, priority: @escaping @Sendable () -> SMBPriority
    ) async throws(SMBError) -> SMBItem {
        try await metadata.run(on: path.share, priority: priority) { metadata, isWanted throws(SMBError) in
            try metadata.perform(on: path.share, while: isWanted) { connection throws(SMBError) in
                try metadata.item(at: path, on: connection)
            }
        }
    }

    // MARK: Opening files

    /// Opens a file for reading.
    ///
    /// The file is open on the server when this returns, and the server's answer
    /// has its size and dates, see ``SMBFile/item``. So this takes one round
    /// trip, on the connection that the reads will use, after connecting it if
    /// need be. A connect that takes longer than
    /// ``SMBConfiguration/connectTimeout`` is not tried again.
    ///
    /// When the task is cancelled, this throws ``SMBError/Code/cancelled`` at
    /// once. If the server is opening the file already, it is closed again in the
    /// background.
    ///
    /// - Throws: ``SMBError/Code/notAFile`` for a folder or a share, and
    ///   ``SMBError/Code/symbolicLink`` for a link, which is not followed.
    public func open(
        _ path: SMBPath, priority: SMBPriority = .interactive
    ) async throws(SMBError) -> SMBFile {
        try await open(path) { priority }
    }

    /// The same, with a priority that can change while the request waits.
    ///
    /// - Parameters:
    ///   - path: The file.
    ///   - priority: Called each time a waiting request is chosen, on any thread.
    ///     It must return quickly.
    public func open(
        _ path: SMBPath, priority: @escaping @Sendable () -> SMBPriority
    ) async throws(SMBError) -> SMBFile {
        guard !login.isClosed else { throw SMBError(.closed) }
        guard !Task.isCancelled else { throw SMBError(.cancelled) }
        guard !path.isShareRoot else { throw SMBError(.notAFile) }
        let media = SMBMediaFile(path, login: login)
        do throws(SMBError) {
            let opening = try SMBRead(0..<0, of: media, waitsForOneConnect: true, priority: priority)
            pool.start(opening)
            _ = try await opening.data
            // A server that opens a folder as a file still says what it is.
            guard let item = media.item, item.kind == .file else { throw SMBError(.notAFile) }
            return SMBFile(item, media, client: self)
        } catch {
            pool.close(media)
            throw error
        }
    }

    /// Opens a file whose attributes are known, from a listing or an earlier
    /// session. This does not ask the server for them again.
    ///
    /// The item is not compared with what the server opens, so it may be older
    /// than the file. If the file has become shorter in the meantime, reads beyond
    /// its end throw ``SMBError/Code/truncated``. Once the server has opened it,
    /// all reads come from that version of the file, see
    /// ``SMBError/Code/fileChanged``.
    ///
    /// - Parameters:
    ///   - item: The file, with its size.
    ///   - priority: Matters only when ``SMBConfiguration/opensFilesEagerly`` is
    ///     set, for opening the file on the server.
    /// - Throws: ``SMBError/Code/notAFile`` for a folder or a share, and
    ///   ``SMBError/Code/symbolicLink`` for a link, which is not followed.
    public func open(
        _ item: SMBItem, priority: SMBPriority = .interactive
    ) async throws(SMBError) -> SMBFile {
        guard !login.isClosed else { throw SMBError(.closed) }
        guard item.kind != .symbolicLink else { throw SMBError(.symbolicLink) }
        guard item.kind == .file, !item.path.isShareRoot else { throw SMBError(.notAFile) }
        let file = SMBFile(item, SMBMediaFile(item.path, login: login), client: self)
        if login.configuration.opensFilesEagerly { try await file.prepare(priority: priority) }
        return file
    }

    // MARK: Ending connections

    /// Replaces every connection, for example after the network has changed.
    ///
    /// Requests and reads that are on their way are cut off and tried once more
    /// on a new connection. Open files stay open, unless they have changed on the
    /// server, see ``SMBError/Code/fileChanged``. Returns at once.
    public func reconnect() {
        metadata.reconnect()
        pool.post(.disconnect(login: login.id, whenIdle: false), to: login)
    }

    /// Lets go of connections that nothing is using, for example when the app goes
    /// to the background. The next request opens a new one.
    ///
    /// While requests are running or waiting, this happens after the last of
    /// them. A connection with open files counts as used and is kept until they
    /// are closed. Without this, a connection is kept for
    /// ``SMBConnectionPool/idleTimeout`` after its last request, or after its last
    /// file is closed. Returns at once.
    public func closeIdleConnections() {
        metadata.closeIdleConnections()
        pool.post(.disconnect(login: login.id, whenIdle: true), to: login)
    }

    /// Closes the client for good, and all of its files. Requests and reads that
    /// are running or waiting, and all later ones, throw
    /// ``SMBError/Code/closed``. Returns at once.
    public func close() {
        login.close()
        metadata.loginClosed()
        pool.post(.disconnect(login: login.id, whenIdle: false), to: login)
    }

    /// Whether ``close()`` has been called.
    public var isClosed: Bool { login.isClosed }
}
