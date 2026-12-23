import Dispatch
import Synchronization

/// Folders, attributes and the share list, on connections of their own: a folder
/// that hangs must not hold up a playing file.
///
/// Requests wait in line and are worked off one at a time, connecting and the
/// retry included, so a client never opens two connections to one share. The
/// actor runs on its own queue, where its methods may block, and nothing else
/// touches the connections. What concerns a request that is already running
/// (`close()`, `reconnect()`) is noted in `line` or in the login, and the wakeup
/// makes the queue look there.
actor SMBMetadata {
    /// Where a server answers which shares it has.
    static let controlShare = "IPC$"
    /// A request that has waited this long goes first, whatever its priority.
    static let patience = 3.0

    private let queue = DispatchSerialQueue(label: "TrimlySMBKit.metadata", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    nonisolated let login: SMBLogin

    private struct Connection {
        let context: SMBContext
        /// When the last request on it ended.
        var used = SMBClock.now
    }

    /// Share name → connection.
    private var connections: [String: Connection] = [:]
    /// How long a connection without a request is kept, in seconds.
    private let idleTimeout: Double
    /// A look at who is idle has been arranged.
    private var willCloseIdle = false
    /// Whether anybody still waits for the request that is running.
    private var isWanted: () -> Bool = { true }
    private let line = Mutex(Line())

    private struct Request: Sendable {
        let id: ObjectIdentifier
        let queued = SMBClock.now
        let share: String
        let priority: @Sendable () -> SMBPriority
        let run: @Sendable (isolated SMBMetadata) -> Void
    }

    private struct Line {
        var waiting: [Request] = []
        /// `work()` is on the queue or about to be.
        var isWorking = false
        /// All connections are to be replaced, the busy one included.
        var reconnects = false
        /// All connections are to be dropped once the line is empty.
        var retires = false
        /// When a server last sent something to a running request.
        var heard = -Double.infinity
        /// Made by the first request that waits for something.
        var wakeup: SMBWakeup?
    }

    init(_ login: SMBLogin, idleTimeout: Duration) {
        self.login = login
        self.idleTimeout = min(idleTimeout, Self.longest).seconds
    }

    /// A year. `Task.sleep` traps on the longest durations.
    private static let longest = Duration.seconds(365 * 86_400)

    // MARK: The line

    /// Runs `work` on the queue when its turn comes. `work` may block, and is
    /// told whether its caller still waits. While it is in line, the connection to
    /// `share` is kept for it.
    ///
    /// A cancelled caller gets `.cancelled` at once. Its request leaves the line,
    /// or is finished without it when it is already running.
    nonisolated func run<Value: Sendable>(
        on share: String,
        priority: @escaping @Sendable () -> SMBPriority,
        _ work: @escaping @Sendable (isolated SMBMetadata, _ isWanted: () -> Bool) throws(SMBError) -> Value
    ) async throws(SMBError) -> Value {
        guard !Task.isCancelled else { throw SMBError(.cancelled) }
        let answer = SMBAnswer<Value>()
        let id = ObjectIdentifier(answer)
        let queued = SMBClock.now
        line.withLock {
            $0.waiting.append(Request(id: id, share: share, priority: priority) { metadata in
                answer.give(Result { () throws(SMBError) in
                    guard !metadata.login.isClosed else { throw SMBError(.closed) }
                    metadata.isWanted = { !answer.isGiven }
                    defer { metadata.isWanted = { true } }
                    return try work(metadata) { !answer.isGiven }
                })
            })
        }
        startWork()
        // The time for the one request ahead that may be connecting, and anew
        // whenever a server is heard of: a long listing ahead is no reason to give
        // up, a server that is silent is.
        let limit = min(login.configuration.connectTimeout + login.configuration.requestTimeout, Self.longest)
        let timeout = Task {
            var left = limit
            while left > .zero {
                guard (try? await Task.sleep(for: left, clock: .suspending)) != nil else { return }
                left = limit - .seconds(SMBClock.now - max(queued, line.withLock { $0.heard }))
            }
            guard giveUp(id) else { return }
            login.log.log(.error, "[SMB-METADATA] timed out in line elapsedMs=\(SMBClock.milliseconds(since: queued))")
            answer.give(.failure(SMBError(.timedOut)))
        }
        defer { timeout.cancel() }
        let result = await withTaskCancellationHandler {
            await answer.result
        } onCancel: {
            _ = giveUp(id)
            answer.give(.failure(SMBError(.cancelled)))
        }
        return try result.get()
    }

    /// How many requests have not had their turn.
    nonisolated var waitingCount: Int { line.withLock { $0.waiting.count } }

    /// Whoever gets the request out of the line decides what becomes of it.
    private nonisolated func takeOut(_ id: ObjectIdentifier) -> Request? {
        line.withLock { line in
            line.waiting.firstIndex { $0.id == id }.map { line.waiting.remove(at: $0) }
        }
    }

    /// Takes a request out of the line that will not run. Returns whether it was
    /// still there.
    private nonisolated func giveUp(_ id: ObjectIdentifier) -> Bool {
        guard takeOut(id) != nil else { return false }
        // A connection may have been kept for it alone, see `closeIdle`.
        line.withLock { $0.wakeup }?.signal()
        return true
    }

    private nonisolated func startWork() {
        let starts = line.withLock { line in
            defer { line.isWorking = true }
            return !line.isWorking
        }
        if starts { queue.async { self.assumeIsolated { $0.work() } } }
    }

    /// Runs requests until none is left, then tidies up.
    private func work() {
        while let request = next() {
            request.run(self)
            closeIdle()
        }
        let drops = line.withLock { line in
            defer { (line.reconnects, line.retires) = (false, false) }
            if login.isClosed { line.wakeup = nil }
            return line.reconnects || line.retires
        }
        if drops || login.isClosed { connections.removeAll() }
        watchIdle()
    }

    /// Drops each connection that has been idle for too long. Returns when the
    /// next one will have been, `.infinity` for none.
    ///
    /// The one a request is `running` on is not idle, nor is one that a request in
    /// line will need. Never to be called while libsmb2 is working.
    @discardableResult
    private func closeIdle(beside running: SMBContext? = nil) -> Double {
        let awaited = line.withLock { Set($0.waiting.map(\.share)) }
        var next = Double.infinity
        for (share, connection) in connections where connection.context !== running && !awaited.contains(share) {
            let end = connection.used + idleTimeout
            if end > SMBClock.now {
                next = min(next, end)
            } else {
                connections[share] = nil
                login.log.log(.info, "[SMB-METADATA] disconnected conn=\(connection.context.label) cause=idle")
            }
        }
        return next
    }

    /// Looks after idle connections while the line is empty. `work()` and the
    /// requests do so while it is not.
    ///
    /// There is one look ahead at most, and none without a connection. It comes on
    /// the queue, so never during a request, and does not keep a client that
    /// nobody else keeps.
    private func watchIdle() {
        guard !line.withLock({ $0.isWorking }) else { return }
        let next = closeIdle()
        guard !willCloseIdle, next < .infinity else { return }
        willCloseIdle = true
        queue.asyncAfter(deadline: .now() + max(next - SMBClock.now, 0)) { [weak self] in
            self?.assumeIsolated {
                $0.willCloseIdle = false
                $0.watchIdle()
            }
        }
    }

    private func next() -> Request? {
        while true {
            let waiting = line.withLock { line in
                if line.waiting.isEmpty { line.isWorking = false }
                return line.waiting
            }
            // Outside the lock: these closures are the caller's code.
            let turns = waiting.map { (priority: $0.priority(), queued: $0.queued) }
            guard let index = Self.next(of: turns, at: SMBClock.now) else { return nil }
            // It may have been cancelled in the meantime.
            if let request = takeOut(waiting[index].id) { return request }
        }
    }

    /// Whose turn it is among requests in the order they came: one that has run
    /// out of patience, or else the first of the highest priority.
    static func next(of waiting: [(priority: SMBPriority, queued: Double)], at now: Double) -> Int? {
        if let first = waiting.first, now - first.queued >= patience { return 0 }
        let highest = waiting.map(\.priority).max()
        return waiting.firstIndex { $0.priority == highest }
    }

    // MARK: Ending connections

    /// Replaces every connection, also the one a request is running on. That
    /// request is tried once more on a new one.
    nonisolated func reconnect() {
        line.withLock { $0.reconnects = true }
        wake()
    }

    /// Drops the connections as soon as no request needs them, without waiting
    /// for the idle timeout.
    nonisolated func closeIdleConnections() {
        line.withLock { $0.retires = true }
        startWork()
    }

    /// To be called when the login has been closed: ends every request, running
    /// or not, and drops the connections.
    nonisolated func loginClosed() { wake() }

    private nonisolated func wake() {
        line.withLock { $0.wakeup }?.signal()
        startWork()
    }

    // MARK: Connections

    /// Runs `operation` on the share's connection, and once more on a new one
    /// after a failure that a new connection may cure.
    func perform<Value>(
        on share: String, while isWanted: () -> Bool,
        _ operation: (SMBContext) throws(SMBError) -> Value
    ) throws(SMBError) -> Value {
        defer { connections[share]?.used = SMBClock.now }
        var isRetry = false
        while true {
            do throws(SMBError) {
                let connection = try connection(to: share)
                guard isWanted() else { throw SMBError(.cancelled) }
                return try operation(connection)
            } catch {
                guard error.isTransient else { throw error }
                let wasConnected = connections.removeValue(forKey: share) != nil
                // A connect that timed out is not repeated: the next in line has
                // waited long enough, and comes with a time of its own.
                guard !isRetry, isWanted(), wasConnected || error.code != .timedOut else { throw error }
                isRetry = true
            }
        }
    }

    private func connection(to share: String) throws(SMBError) -> SMBContext {
        if takeReconnect() { connections.removeAll() }
        if let existing = connections[share] { return existing.context }
        let connection = try connect(to: share)
        connections[share] = Connection(context: connection)
        return connection
    }

    /// One deadline covers the name lookup and the handshake.
    private func connect(to share: String) throws(SMBError) -> SMBContext {
        let started = SMBClock.now
        let deadline = started + login.configuration.connectTimeout.seconds
        let connection = try SMBContext(login, share: share)
        do throws(SMBError) {
            try dial(connection, until: deadline)
            try connection.raceAddresses()
            try wait(for: connection.connected, on: connection) { _ in deadline }
            if let error = connection.connectError { throw error }
            login.log.log(.info, "[SMB-METADATA] connected conn=\(connection.label) "
                + "elapsedMs=\(SMBClock.milliseconds(since: started)) \(connection.negotiated)")
            return connection
        } catch {
            logFailure("connect", of: connection, error, since: started)
            throw error
        }
    }

    private func dial(_ connection: SMBContext, until deadline: Double) throws(SMBError) {
        let wakeup = try wakeup()
        try checkWanted(until: deadline)
        let returned = Mutex<Int32?>(nil)
        SMBDialer.dial(connection, log: login.log) { status in
            returned.withLock { $0 = status }
            wakeup.signal()
        }
        while true {
            wakeup.clear()
            if let status = returned.withLock({ $0 }) {
                guard status == 0 else { throw SMBError(.unreachable) }
                return
            }
            // The helper has the connection. Leaving here just lets go of it.
            try checkWanted(until: deadline)
            wakeup.wait(until: min(deadline, closeIdle()))
        }
    }

    /// Sends one request and waits for its answer, whatever that says. What
    /// `request` hands to libsmb2 has to stay valid until this returns or throws,
    /// not longer: a request without an answer takes its connection down.
    ///
    /// Such a request can be many round trips, as for a long folder, and one reply
    /// can take long on a slow link. So the server has its time anew whenever some
    /// of an answer arrives. When nobody waits for the request any more it does
    /// not, or the next in line would have to wait for all of it.
    func exchange(
        on connection: SMBContext, _ request: (SMBContext, SMBReply) -> Int32
    ) throws(SMBError) -> SMBReply {
        let reply = SMBReply()
        let limit = login.configuration.requestTimeout.seconds
        do throws(SMBError) {
            guard connection.pointer != nil, request(connection, reply) == 0 else { throw SMBError(.connectionLost) }
            try wait(for: reply, on: connection) { heard in (isWanted() ? heard : reply.start) + limit }
        } catch {
            withExtendedLifetime(reply) { connection.destroy() }
            logFailure("request", of: connection, error, since: reply.start)
            throw error
        }
        return reply
    }

    /// `deadline` is asked again after each sign of life, with the time of the
    /// latest one, or of the request before there is any.
    private func wait(
        for reply: SMBReply, on connection: SMBContext, until deadline: (_ heard: Double) -> Double
    ) throws(SMBError) {
        let wakeup = try wakeup()
        var heard = reply.start
        while reply.status == nil {
            wakeup.clear()
            let deadline = deadline(heard)
            try checkWanted(until: deadline)
            do throws(SMBError) {
                let idle = closeIdle(beside: connection)
                guard try connection.service(until: min(deadline, idle), or: wakeup) else { continue }
                heard = SMBClock.now
                line.withLock { $0.heard = heard }
            } catch {
                guard reply.status != nil else { throw error }
            }
        }
    }

    private func checkWanted(until deadline: Double) throws(SMBError) {
        guard !login.isClosed else { throw SMBError(.closed) }
        if takeReconnect() {
            connections.removeAll()
            throw SMBError(.connectionLost)
        }
        guard SMBClock.now < deadline else { throw SMBError(.timedOut) }
    }

    private func takeReconnect() -> Bool {
        line.withLock { line in
            defer { line.reconnects = false }
            return line.reconnects
        }
    }

    private func wakeup() throws(SMBError) -> SMBWakeup {
        try line.withLock { line throws(SMBError) in
            if let wakeup = line.wakeup { return wakeup }
            let wakeup = try SMBWakeup()
            line.wakeup = wakeup
            return wakeup
        }
    }

    private func logFailure(_ stage: String, of connection: SMBContext, _ error: SMBError, since start: Double) {
        guard error.code != .closed else { return }
        login.log.log(.error, "[SMB-METADATA] \(stage) failed conn=\(connection.label) error=\(error) "
            + "elapsedMs=\(SMBClock.milliseconds(since: start))")
    }
}
