import Darwin
import Foundation
internal import SMB2

/// Reads files over one connection. This is the state machine; the thread that
/// runs it and the mailbox it gets its commands from are ``SMBMediaConnection``.
///
/// ## What it owns
///
/// One connection at a time, which is for one ``SMBTree``, with the handles of
/// the files open on it and everything that waits for an answer. All of it
/// belongs to the driver's thread, and so does every call into libsmb2, with one
/// exception: while a ``Dial`` is out, its context belongs to a helper thread.
///
/// libsmb2 keeps pointers to the ``SMBReply`` of each request and to the memory
/// each READ fills, until it has called back. Destroying a context calls back
/// for everything that is pending. So the context always goes first, then what
/// it pointed to, and never inside `smb2_service_fd`. Callbacks only note the
/// result down.
///
/// ## What it does
///
/// The thread calls ``step(_:at:)`` and ``wait(or:)`` in turn. A step takes in the
/// commands and then goes through these stages, starting over when one of them
/// finds the connection lost:
///
/// 1. Take the answers that have arrived. First, because an answer explains why
///    the connection ended better than the end of the socket does, and because
///    one that came in time must not count as late.
/// 2. Give up what is overdue.
/// 3. Drop the reads nobody waits for, before anything is sent for them.
/// 4. Send CLOSEs, which wait for the last READ of their file.
/// 5. Decide whom the connection is for, and connect if need be.
/// 6. Open files and send READs, as many as the window has room for.
///
/// After that, nothing can be done before an answer, a command or a deadline
/// comes, and ``wait(or:)`` waits for exactly these.
final class SMBMediaDriver {
    enum Command: Sendable {
        case read(SMBRead)
        /// The file is closed.
        case close(file: UUID)
        /// Give up a login's connection, `whenIdle` only once nothing uses it.
        case disconnect(login: UUID, whenIdle: Bool)
        /// The dial has returned, with libsmb2's status.
        case dialled(Int32)
    }

    private enum State {
        case disconnected
        /// Waiting for the dial.
        case dialling
        case signingIn
        case connected
    }

    /// A connect whose name lookup runs on a helper thread, which has the context
    /// to itself until `status` is there. There is never a second one, because
    /// nothing ends a lookup that hangs. One that nobody wants any more is kept
    /// until it returns, in case somebody does.
    private struct Dial {
        let tree: SMBTree
        let context: SMBContext
        var status: Int32?
    }

    /// A READ that libsmb2 has not answered.
    private struct Sent {
        var block: SMBBlock
        let handle: OpaquePointer
        /// No other READ was out when it was sent.
        let foundLinkEmpty: Bool
        let reply = SMBReply()

        /// The bytes that came, 0 at the end of the file and after a failure.
        var receivedCount: Int { min(max(Int(reply.status ?? 0), 0), block.count) }
    }

    /// Starts a dial, which ends with `.dialled`.
    private let startDial: (SMBContext) -> Void
    /// How long a connection without an open file is kept.
    private let idleTimeout: Double
    private let log: SMBLog
    /// Names the thread in the log.
    private let label: String

    // The connection. `tree` is whom it is for, `nil` when disconnected.
    private var state = State.disconnected
    private(set) var tree: SMBTree?
    private var dial: Dial?
    /// From the end of the dial on.
    private var context: SMBContext?
    /// When `tree` began to wait for its connection.
    private var asked = 0.0
    private var turn = SMBConnectionTurn(began: 0, handshake: 0)
    private var endsWhenIdle = false
    private var idleSince: Double?
    /// Why the connection is of no more use, until the next step sees to it.
    private var broken: (error: SMBError, cause: String)?

    // What is open on it.
    private var handles: [UUID: OpaquePointer] = [:]
    /// Files whose OPEN waits for its answer.
    private var opening: [(file: SMBMediaFile, reply: SMBReply, foundLinkEmpty: Bool)] = []
    /// Files that are closed, but not on the server.
    private var closing: Set<UUID> = []
    /// CLOSEs that wait for their answer.
    private var closes: [SMBReply] = []

    // The reads.
    /// Not sent, for `tree` and for others that wait for the connection.
    private var pending: [SMBBlock] = []
    private var sent: [Sent] = []
    private var window = SMBReadWindow()
    private var order = SMBReadOrder()
    /// Outlives the connection: a link that is too slow may be why it was lost.
    private var readSize = SMBReadSize()
    /// When the latest READ was sent that this connection has answered.
    private var lastAnswered: Double?
    /// When bytes of a file last arrived. Outlives the connection: otherwise all
    /// who have been in line for long would run out of time when it is lost.
    private var lastDelivery = -Double.infinity
    /// Whether the turn has seen a READ.
    private var hasRead = false
    /// The turn is over. Nothing more is sent, and the last answer to what is on
    /// its way ends it, not a time.
    private var isHandingOver = false

    private var connectionLog = SMBLogBudget(lines: 20, seconds: 10)
    private var fileLog = SMBLogBudget(lines: 10, seconds: 10)
    private var slowLog = SMBLogBudget(lines: 1, seconds: 5)

    init(label: String, idleTimeout: Duration, log: SMBLog, startDial: @escaping (SMBContext) -> Void) {
        self.label = label
        self.idleTimeout = idleTimeout.seconds
        self.log = log
        self.startDial = startDial
    }

    deinit { end() }

    // MARK: For the thread

    /// Does everything that can be done now.
    func step(_ commands: [Command], at instant: Double? = nil) {
        for command in commands { accept(command, at: instant) }
        while true {
            do throws(SMBError) {
                return try advance(at: instant ?? SMBClock.now)
            } catch {
                // Each round spends a retry of every read that waited for the
                // connection, or ends it, so this comes to an end.
                disconnect(after: error)
            }
        }
    }

    /// Waits until ``step(_:at:)`` can do more.
    func wait(or wakeup: SMBWakeup) {
        let deadline = deadlines.nearest
        guard let context else {
            wakeup.wait(until: deadline)
            return
        }
        // Also when idle: a connection the server has ended is replaced before
        // the next read finds out.
        do throws(SMBError) {
            try context.service(until: deadline, or: wakeup)
        } catch {
            broken = (error, "failure")
        }
    }

    /// Whether anything is going on.
    var isBusy: Bool {
        state == .dialling || state == .signingIn || !pending.isEmpty || !sent.isEmpty
            || !opening.isEmpty || !closing.isEmpty || !closes.isEmpty
    }

    /// Whom the connection is for, or an unwanted dial that has not returned.
    /// `nil` when the thread has nothing left to look after.
    var boundTree: SMBTree? { tree ?? dial?.tree }

    /// Ends everything.
    func end() {
        let reads = pending.map(\.read) + sent.map(\.block.read)
        pending.removeAll()
        disconnect()
        dial = nil
        for read in reads { read.fail(SMBError(.closed)) }
    }

    // MARK: Time

    /// Everything that time alone can bring about. The only place that knows: a
    /// deadline missing here is never kept, see ``SMBDeadlines``.
    private var deadlines: SMBDeadlines {
        var result = SMBDeadlines()
        if let tree {
            let configuration = tree.login.configuration
            let limit = configuration.requestTimeout.seconds
            if state == .dialling || state == .signingIn {
                result.answer = asked + configuration.connectTimeout.seconds
            }
            for reply in closes + opening.map(\.reply) { result.answer = min(result.answer, reply.start + limit) }
            for read in sent { result.answer = min(result.answer, read.reply.start + patience(with: read)) }
            if !isHandingOver { result.turn = turnEnd }
        }
        for block in unanswered { result.read = min(result.read, expiry(of: block)) }
        if let idleSince { result.idle = endsWhenIdle ? idleSince : idleSince + idleTimeout }
        return result
    }

    /// Whatever somebody still waits for, sent or not.
    private var unanswered: [SMBBlock] {
        (pending + sent.map(\.block)).filter { !$0.read.isFinished }
    }

    /// Being in line does not count while bytes arrive, whoever they are for:
    /// what has waited for long goes first, so everybody's turn comes. A READ or
    /// an OPEN that hangs while others are answered has a deadline of its own,
    /// and a retry at most, see ``SMBReadRetry``.
    private func expiry(of block: SMBBlock) -> Double {
        max(block.queued, lastDelivery) + block.tree.login.configuration.readTimeout.seconds
    }

    /// How long the answer to a READ may take.
    private func patience(with read: Sent) -> Double {
        SMBReadRetry.patience(
            read.block.tree.login.configuration.requestTimeout.seconds,
            overtakenBy: (lastAnswered ?? -.infinity) - read.reply.start, isRetry: read.block.isRetry
        )
    }

    /// From when on the connection may go to another tree that waits.
    private var turnEnd: Double {
        let others = pending.filter { $0.tree != tree }
        guard !others.isEmpty else { return .infinity }
        let isWanted = pending.contains { $0.tree == tree }
        // A tree that has not sent a READ yet has not had its turn.
        if isWanted, state != .connected || !hasRead { return .infinity }
        guard state == .connected else { return -.infinity }
        return turn.end(playerWaits: others.contains { $0.priority == .playback })
    }

    private func expire(at now: Double) throws(SMBError) {
        let due = deadlines
        if due.answer <= now {
            for index in sent.indices where now >= sent[index].reply.start + patience(with: sent[index]) {
                // This one has had the time of both attempts, if it was given it.
                // Otherwise the loss of the connection counts as the first.
                let limit = sent[index].block.tree.login.configuration.requestTimeout.seconds
                if patience(with: sent[index]) > limit { sent[index].block.isRetry = true }
                readSize.expired(sent[index].block.count)
            }
            throw SMBError(.timedOut)
        }
        if due.read <= now {
            for block in unanswered where expiry(of: block) <= now { block.read.fail(SMBError(.timedOut)) }
        }
        if due.idle <= now {
            log.log(.info, "[SMB-MEDIA] disconnected conn=\(connectionLabel) cause=idle")
            disconnect()
        }
    }

    // MARK: The stages of a step

    private func accept(_ command: Command, at instant: Double?) {
        switch command {
        case .read(let read):
            pending.append(SMBBlock(read, at: instant ?? SMBClock.now))
        case .close(let id):
            if handles[id] != nil || isOpening(id) { closing.insert(id) }
        case .disconnect(let login, let whenIdle):
            guard tree?.login.id == login else { return }
            if whenIdle { endsWhenIdle = true } else { broken = (SMBError(.connectionLost), "request") }
        case .dialled(let status):
            dial?.status = status
        }
    }

    private func advance(at now: Double) throws(SMBError) {
        try takeAnswers(at: now)
        if let broken { throw broken.error }
        try expire(at: now)
        dropUnwanted()
        try sendCloses()
        if try hasConnection(at: now) { try sendReads(at: now) }
        idleSince = tree != nil && !isBusy && handles.isEmpty ? idleSince ?? now : nil
    }

    private func dropUnwanted() {
        // READs on their way are finished without their caller.
        for block in sent.map(\.block) + pending {
            if block.file.isClosed { block.read.fail(SMBError(.closed)) }
            if block.file.hasChanged { block.read.fail(SMBError(.fileChanged)) }
        }
        pending.removeAll(where: \.read.isFinished)
    }

    // MARK: Whom the connection is for

    /// Whether there is a connection that reads may be sent on. If not, does what
    /// can be done to get one.
    private func hasConnection(at now: Double) throws(SMBError) -> Bool {
        isHandingOver = false
        let own = pending.filter { $0.tree == tree }
        if state == .dialling, own.isEmpty {
            // Whoever wanted the connection gave up.
            state = .disconnected
            tree = nil
        }
        if state == .connected {
            turn.update(
                at: now, isWorking: !own.isEmpty || !sent.isEmpty,
                isPlaying: own.contains { $0.priority == .playback } || sent.contains { $0.block.priority == .playback }
            )
        }
        if let dial, dial.status != nil, state != .dialling || dial.tree != tree {
            dial.context.destroy()
            self.dial = nil
        }
        if turnEnd <= now {
            guard sent.isEmpty, opening.isEmpty else {
                isHandingOver = true
                return false
            }
            let next = pending.filter { $0.tree != tree }.min {
                (SMBReadOrder.rank($0.priority, waited: now - $0.queued), $0.queued)
                    < (SMBReadOrder.rank($1.priority, waited: now - $1.queued), $1.queued)
            }
            guard let next else { return false }
            if tree != nil { log.log(.info, "[SMB-LANE] handed to another share lane=\(label)") }
            disconnect()
            tree = next.tree
            state = .dialling
            asked = now
        }
        if state == .dialling { try dialOn() }
        return state == .connected
    }

    /// Takes the connect as far as it goes without waiting.
    private func dialOn() throws(SMBError) {
        guard let tree else { return }
        if dial == nil {
            let context = try SMBContext(tree.login, share: tree.share)
            dial = Dial(tree: tree, context: context)
            startDial(context)
        }
        guard let dial, let status = dial.status else { return }
        self.dial = nil
        context = dial.context
        state = .signingIn
        guard status == 0 else { throw SMBError(.unreachable) }
        try dial.context.raceAddresses()
    }

    private func disconnect() {
        context?.destroy() // first, see the top
        context = nil
        opening.removeAll()
        closes.removeAll()
        sent.removeAll()
        handles.removeAll()
        closing.removeAll()
        state = .disconnected
        tree = nil
        broken = nil
        endsWhenIdle = false
        idleSince = nil
        window = SMBReadWindow()
        lastAnswered = nil
        hasRead = false
    }

    /// Disconnects and decides about each read that was on the connection or
    /// waited for it.
    private func disconnect(after error: SMBError) {
        let (lost, cause, wasConnected) = (connectionLabel, broken?.cause ?? "failure", state == .connected)
        let opened = Set(opening.map(\.file.id))
        let hadAnswered = lastAnswered != nil
        let wasSent = sent.map(\.block)
        let waited = pending.filter { $0.tree == tree }
        pending.removeAll { $0.tree == tree }
        disconnect()

        func stage(of block: SMBBlock) -> SMBReadRetry.Stage {
            if hadAnswered, !opened.contains(block.file.id) { return .queued }
            // `asked` is still that of the connection that was lost.
            let hasWaited = !wasConnected && block.queued <= asked
            return hasWaited && block.read.waitsForOneConnect ? .connectingOnce : .connecting
        }

        var fates: [SMBReadRetry.Fate: Int] = [:]
        func decide(_ block: SMBBlock, _ stage: SMBReadRetry.Stage) {
            guard !block.read.isFinished else { return }
            let fate = SMBReadRetry.fate(after: error, stage: stage, isRetry: block.isRetry)
            fates[fate, default: 0] += 1
            guard fate != .fail else { return block.read.fail(error) }
            var block = block
            if fate == .retry { block.isRetry = true }
            pending.append(block)
        }
        for block in wasSent { decide(block, .sent) }
        for block in waited { decide(block, stage(of: block)) }

        guard let note = connectionLog.admit(now: SMBClock.now) else { return }
        let reads = "retried=\(fates[.retry] ?? 0) requeued=\(fates[.keep] ?? 0) failed=\(fates[.fail] ?? 0)\(note)"
        guard cause != "request" else {
            log.log(.info, "[SMB-MEDIA] disconnected conn=\(lost) cause=request \(reads)")
            return
        }
        // Nobody minds the end of a connection that was not in use.
        log.log(
            fates.isEmpty ? .info : .error,
            "[SMB-MEDIA] \(wasConnected ? "connection lost" : "connect failed") conn=\(lost) cause=\(cause) "
                + "error=\(error)\(wasConnected ? "" : " elapsedMs=\(SMBClock.milliseconds(since: asked))") \(reads)"
        )
    }

    // MARK: Taking answers

    private func takeAnswers(at now: Double) throws(SMBError) {
        guard let context else { return }
        if state == .signingIn, context.connected.status != nil {
            if let error = context.connectError { throw error }
            state = .connected
            turn = SMBConnectionTurn(began: now, handshake: now - asked)
            if let note = connectionLog.admit(now: now) {
                log.log(.info, "[SMB-MEDIA] connected conn=\(connectionLabel) "
                    + "elapsedMs=\(SMBClock.milliseconds(since: asked)) \(context.negotiated)\(note)")
            }
        }
        closes.removeAll { $0.status != nil }
        try takeReads(at: now)
        try takeOpens(at: now)
    }

    private func takeReads(at now: Double) throws(SMBError) {
        var answered: [Sent] = []
        // One that found the login or the share gone stays, so that losing the
        // connection decides about it.
        sent.removeAll { read in
            guard read.reply.status != nil, read.reply.failure != .connection else { return false }
            answered.append(read)
            return true
        }
        for read in answered where read.foundLinkEmpty && read.receivedCount > 0 {
            window.answered(after: now - read.reply.start, bytes: read.receivedCount)
        }
        if !answered.isEmpty {
            window.delivered(answered.reduce(0) { $0 + $1.receivedCount }, at: now, isIdle: sent.isEmpty)
        }
        for read in answered {
            readSize.answered(
                after: now - read.reply.start, count: read.receivedCount, alone: read.foundLinkEmpty,
                timeout: read.block.tree.login.configuration.requestTimeout.seconds
            )
            take(read, at: now)
        }
        if sent.contains(where: { $0.reply.status != nil }) { throw SMBError(.connectionLost) }
    }

    private func take(_ read: Sent, at now: Double) {
        var block = read.block
        let count = read.receivedCount
        lastAnswered = max(lastAnswered ?? 0, read.reply.start)
        if count > 0 {
            lastDelivery = now
            if now - read.reply.start >= 1, let note = slowLog.admit(now: now) {
                log.log(.info, "[SMB-MEDIA] slow read conn=\(connectionLabel) file=\(block.file.label) "
                    + "offset=\(block.offset) returned=\(count) "
                    + "elapsedMs=\(SMBClock.milliseconds(since: read.reply.start))\(note)")
            }
            block.file.readWindow = window.limit
            _ = block.removeFirst(count, at: now)
            if block.count > 0 { pending.append(block) } // a short answer
            block.read.arrived(count)
            return
        }
        // The file's own trouble: the others keep their connection.
        var error: SMBError
        switch read.reply.failure {
        case .request(let own)?: error = own
        case .handle?:
            // Several READs can find the same handle gone. Only the first one
            // drops it, the others may already see its replacement. libsmb2 frees
            // the old one with the context.
            if handles[block.file.id] == read.handle { forgetHandle(of: block.file.id) }
            if !block.isRetry {
                logFailure("read", of: block.file, at: block.offset, read.reply, "retrying=reopen")
                block.isRetry = true
                pending.append(block)
                return
            }
            error = SMBError(.connectionLost, status: read.reply.ntStatus)
        case .connection?, nil: error = SMBError(.truncated) // the end of the file, too early
        }
        logFailure("read", of: block.file, at: block.offset, read.reply, "error=\(error)")
        block.read.fail(error)
    }

    private func takeOpens(at now: Double) throws(SMBError) {
        let answered = opening.filter { $0.reply.status != nil && $0.reply.failure != .connection }
        opening.removeAll { open in answered.contains { $0.reply === open.reply } }
        for open in answered {
            // A refusal takes a round trip like any other answer.
            if open.foundLinkEmpty { window.answered(after: now - open.reply.start, bytes: 0) }
            try takeOpen(of: open.file, open.reply)
        }
        // As in `takeReads`.
        if opening.contains(where: { $0.reply.status != nil }) { throw SMBError(.connectionLost) }
    }

    private func takeOpen(of file: SMBMediaFile, _ reply: SMBReply) throws(SMBError) {
        if let created = reply.created {
            guard let pointer = context?.pointer, let handle = SMBCreate.handle(from: created, on: pointer) else {
                throw SMBError(.connectionLost)
            }
            handles[file.id] = handle
            file.readWindow = window.limit
            guard !file.isStillTheSame(as: SMBItem(path: file.path, created)) else { return }
            // Nothing goes out on this handle but the CLOSE, whether or not the
            // caller closes the file as well. `dropUnwanted` ends its reads.
            closing.insert(file.id)
            logFailure("open", of: file, at: 0, reply, "error=\(SMBError(.fileChanged))")
            return
        }
        // A wrong path or a missing right cannot fail another file.
        let error = if case .request(let own) = reply.failure { own } else {
            SMBError(.connectionLost, status: reply.ntStatus)
        }
        closing.remove(file.id)
        logFailure("open", of: file, at: 0, reply, "error=\(error)")
        for block in pending where block.file === file { block.read.fail(error) }
    }

    private func isOpening(_ id: UUID) -> Bool { opening.contains { $0.file.id == id } }

    private func forgetHandle(of id: UUID) {
        handles[id] = nil
        closing.remove(id)
    }

    // MARK: Sending

    /// How many OPENs may be on their way at once, and how many CLOSEs beside
    /// them: closing a folder of files must not hold up the next one.
    private func requestLimit(on context: UnsafeMutablePointer<smb2_context>) -> Int {
        context.pointee.credits > 16 ? 8 : 1
    }

    private func sendCloses() throws(SMBError) {
        guard state == .connected, let context, let pointer = context.pointer else { return }
        let limit = requestLimit(on: pointer)
        for id in closing where closes.count < limit {
            guard let handle = handles[id], !sent.contains(where: { $0.block.file.id == id }) else { continue }
            forgetHandle(of: id)
            let reply = SMBReply()
            closes.append(reply)
            guard smb2_close_async(pointer, handle, SMBReply.callback, reply.pointer) == 0 else {
                throw SMBError(.connectionLost)
            }
        }
    }

    private func sendReads(at now: Double) throws(SMBError) {
        guard let context, let pointer = context.pointer else { throw SMBError(.connectionLost) }
        while sent.count < 32 {
            // Without a handle there is nothing to send but the OPEN.
            let mayOpen = opening.count < requestLimit(on: pointer)
            let candidates = pending.indices.filter {
                let id = pending[$0].file.id
                guard pending[$0].tree == tree, handles[id] != nil || mayOpen && !isOpening(id) else { return false }
                return readSize.admitsFile(with: sent.reduce(0) { $0 + ($1.block.file.id == id ? $1.block.count : 0) })
            }
            func key(_ index: Int) -> (Int, Double) {
                let (block, opens) = (pending[index], handles[pending[index].file.id] == nil)
                return (order.rank(block.priority, waited: now - block.queued, opens: opens), block.queued)
            }
            guard let index = candidates.min(by: { key($0) < key($1) }) else { break }
            let (file, priority) = (pending[index].file, pending[index].priority)
            guard let handle = handles[file.id] else {
                try open(file, on: pointer)
                continue
            }
            if pending[index].count == 0 { // only the handle was wanted
                pending.remove(at: index).read.arrived(0)
                continue
            }
            // libsmb2 cuts a READ to the credits it has. Give it none without any.
            let credits = Int(pointer.pointee.credits)
            guard credits > 0 else { break }
            let size = min(
                pending[index].count, readSize.limit, Int(smb2_get_max_read_size(pointer)), credits * 65_536
            )
            guard size > 0 else { throw SMBError(.connectionLost) }
            // Any room is enough for a whole block. Cut to what there is, a long
            // stream among small reads would end up in ever smaller pieces, which
            // never grow together again. Waiting for room for all of it would
            // leave the link idle.
            let outstanding = sent.reduce(0) { $0 + $1.block.count }
            guard outstanding < window.limit, readSize.admits(size, beside: outstanding) else { break }

            order.sent(priority, bytes: size, beside: Set(candidates.map { pending[$0].priority }))
            let read = Sent(
                block: pending[index].removeFirst(size, at: now), handle: handle, foundLinkEmpty: sent.isEmpty
            )
            if pending[index].count == 0 { pending.remove(at: index) }
            sent.append(read)
            window.sent(at: now)
            hasRead = true
            guard smb2_pread_async(
                pointer, handle, read.block.read.destination(of: read.block.offset), UInt32(size),
                UInt64(read.block.offset), SMBReply.callback, read.reply.pointer
            ) == 0 else { throw SMBError(.connectionLost) }
        }
        // No answer is on its way that could bring credits.
        if sent.isEmpty, closes.isEmpty, opening.isEmpty, pointer.pointee.credits <= 0,
           pending.contains(where: { $0.tree == tree }) {
            throw SMBError(.connectionLost)
        }
    }

    private func open(_ file: SMBMediaFile, on context: UnsafeMutablePointer<smb2_context>) throws(SMBError) {
        let reply = SMBReply()
        opening.append((file, reply, foundLinkEmpty: sent.isEmpty))
        guard SMBCreate.openFile(at: file.path, on: context, reply: reply) == 0 else { throw SMBError(.connectionLost) }
    }

    // MARK: Log

    private var connectionLabel: String { context?.label ?? dial?.context.label ?? "-" }

    private func logFailure(
        _ stage: String, of file: SMBMediaFile, at offset: Int64, _ reply: SMBReply, _ outcome: String
    ) {
        guard let note = fileLog.admit(now: SMBClock.now) else { return }
        log.log(.error, "[SMB-MEDIA] \(stage) failed conn=\(connectionLabel) file=\(file.label) offset=\(offset) "
            + "status=0x\(String(reply.ntStatus, radix: 16)) \(outcome)\(note)")
    }
}
