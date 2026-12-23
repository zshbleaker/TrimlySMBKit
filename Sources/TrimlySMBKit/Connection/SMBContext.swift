import Darwin
import Foundation
internal import SMB2

/// Where libsmb2 puts the answer to one request. It must outlive the request:
/// destroying a context calls back everything that is still pending.
final class SMBReply {
    var start = SMBClock.now
    /// libsmb2's status, a negated errno for a failure. `nil` until the answer.
    var status: Int32?
    /// The server's own code behind a failed status.
    var ntStatus: UInt32 = 0
    var handle: OpaquePointer?
    /// What a CREATE of ``SMBCreate`` opened, `nil` when it failed. The create
    /// contexts it points to are gone.
    var created: smb2_create_reply?
    var pointer: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    static let callback: smb2_command_cb = { context, status, data, pointer in
        guard let pointer else { return }
        let reply = Unmanaged<SMBReply>.fromOpaque(pointer).takeUnretainedValue()
        reply.status = status
        if status < 0 { reply.ntStatus = UInt32(bitPattern: smb2_get_nterror(context)) }
        reply.handle = OpaquePointer(data)
    }
}

/// One libsmb2 context, which is one connection to one share, and the steps that
/// everything driving one takes the same way.
///
/// It belongs to one thread or queue at a time; while ``SMBDialer`` has it, to
/// the helper thread. Dropping the last reference destroys it, on whichever
/// thread that happens.
final class SMBContext {
    /// `nil` once the context is destroyed.
    private(set) var pointer: UnsafeMutablePointer<smb2_context>?
    let login: SMBLogin
    /// Names the connection in the log.
    let label = String(UUID().uuidString.prefix(8))
    /// The answer to the connect.
    let connected = SMBReply()
    private let share: String
    private let user: String
    /// A socket that writing to could end the process.
    private var isUnprotected = false
    /// When to try the server's next address beside those already tried.
    private var nextAddress: Double?

    /// Prepares a connection. ``SMBDialer`` starts it.
    init(_ login: SMBLogin, share: String) throws(SMBError) {
        guard login.server != nil else { throw SMBError(.invalidHost) }
        let credentials = try login.credentials.resolved()
        self.login = login
        self.share = share
        user = credentials.user
        guard let context = smb2_init_context() else { throw SMBError(.failed, posixCode: errno) }
        pointer = context
        smb2_set_opaque(context, Unmanaged.passUnretained(self).toOpaque())
        smb2_fd_event_callbacks(context, Self.prepareSocket, nil)
        smb2_set_security_mode(context, UInt16(SMB2_NEGOTIATE_SIGNING_ENABLED))
        smb2_set_authentication(context, Int32(SMB2_SEC_NTLMSSP.rawValue))
        // Not called with 0: that means "never encrypt", which shuts out shares
        // that demand it.
        if login.requiresEncryption { smb2_set_seal(context, 1) }
        smb2_set_domain(context, credentials.domain)
        smb2_set_workstation(context, credentials.workstation)
        smb2_set_user(context, user)
        smb2_set_password(context, credentials.password)
    }

    deinit { destroy() }

    /// Closes the connection and answers whatever is still pending, so replies
    /// and buffers may be released only afterwards. Never call it inside
    /// `smb2_service_fd`.
    func destroy() {
        guard let pointer else { return }
        self.pointer = nil
        smb2_destroy_context(pointer)
    }

    // MARK: Connecting

    /// Looks the host up and starts connecting, for ``SMBDialer`` only. Anything
    /// but 0 is a failure.
    func connect() -> Int32 {
        smb2_connect_share_async(pointer, login.server, share, user, SMBReply.callback, connected.pointer)
    }

    /// libsmb2 reports each socket it opens, before it writes to it.
    private static let prepareSocket: smb2_change_fd_cb = { context, fd, command in
        guard command == Int32(SMB2_ADD_FD), let owner = smb2_get_opaque(context) else { return }
        func set(_ level: Int32, _ option: Int32, _ value: Int32) -> Bool {
            var value = value
            return setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
        }
        // Without it, writing after the server hung up raises SIGPIPE and ends
        // the process. It also fails when an address has already refused, about
        // one in 400 times on loopback, but nothing is ever written to that
        // socket.
        if !set(SOL_SOCKET, SO_NOSIGPIPE, 1) {
            var socket = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&socket, 1, 0) != 1 || socket.revents & Int16(POLLHUP) == 0 {
                Unmanaged<SMBContext>.fromOpaque(owner).takeUnretainedValue().isUnprotected = true
            }
        }
        // Notices a server that vanished: 60 s of silence, then 4 probes 15 s
        // apart, or 120 s without an acknowledgement. A waking NAS takes 15–40 s.
        // Best effort, a connection without these still works.
        _ = set(SOL_SOCKET, SO_KEEPALIVE, 1)
        _ = set(IPPROTO_TCP, TCP_KEEPALIVE, 60)
        _ = set(IPPROTO_TCP, TCP_KEEPINTVL, 15)
        _ = set(IPPROTO_TCP, TCP_KEEPCNT, 4)
        _ = set(IPPROTO_TCP, TCP_RXT_CONNDROPTIME, 120)
    }

    /// Tries the first few addresses of a server on the local network at once.
    /// To be called when the dial has returned.
    ///
    /// Such a server can publish several addresses on each of two interfaces. A
    /// congested Wi-Fi port may still answer within the 100 ms that libsmb2 gives
    /// each address, before the much faster Ethernet port gets a chance. Only
    /// the address that connects first negotiates and signs in.
    func raceAddresses() throws(SMBError) {
        guard let pointer, login.hasUnequalAddresses else { return }
        for _ in 1..<4 {
            var count = 0
            var wait: Int32 = -1
            guard smb2_get_fds(pointer, &count, &wait) != nil, wait >= 0 else { break }
            guard smb2_service_fd(pointer, -1, 0) >= 0 else { throw SMBError(.unreachable) }
        }
    }

    /// What was agreed with the server and how far away it is, for the log line
    /// of a connection that has come up.
    var negotiated: String {
        guard let pointer else { return "" }
        let context = pointer.pointee
        var roundTrip: Int?
        var info = tcp_connection_info()
        var length = socklen_t(MemoryLayout<tcp_connection_info>.size)
        if getsockopt(smb2_get_fd(pointer), IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &length) == 0 {
            roundTrip = Int(info.tcpi_srtt)
        }
        return Self.negotiation(
            dialect: context.dialect, encrypted: context.seal != 0,
            maximumRead: Int(smb2_get_max_read_size(pointer)), roundTripMilliseconds: roundTrip
        )
    }

    /// `dialect=3.1.1 encrypted=no maxRead=8388608 rttMs=2`. The round trip is
    /// TCP's smoothed estimate, 0 below a millisecond, and left out when the
    /// system has none.
    static func negotiation(
        dialect: UInt16, encrypted: Bool, maximumRead: Int, roundTripMilliseconds: Int?
    ) -> String {
        // The dialect is one hexadecimal digit for each part of the version.
        let (major, minor, revision) = (dialect >> 8, dialect >> 4 & 0xF, dialect & 0xF)
        let version = revision == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(revision)"
        let roundTrip = roundTripMilliseconds.map { " rttMs=\($0)" } ?? ""
        return "dialect=\(version) encrypted=\(encrypted ? "yes" : "no") maxRead=\(maximumRead)\(roundTrip)"
    }

    /// Why the connect failed. `nil` if it did not, or if nothing explains it.
    var connectError: SMBError? {
        var handshake = SMBHandshake()
        if let context = pointer?.pointee {
            handshake.dialect = context.dialect
            handshake.reachedShare = context.hdr.command == UInt16(SMB2_TREE_CONNECT.rawValue)
            // The keys exist from the end of the login on.
            handshake.lacksCipher = context.enc_keys_ready != 0 && context.dialect >= 0x0311 && context.cypher == 0
        }
        return SMBReplyFailure.connectError(
            status: connected.status, ntStatus: connected.ntStatus,
            handshake: handshake, encrypted: login.requiresEncryption
        )
    }

    // MARK: Working

    /// Waits until the server has something to say, `wakeup` is signalled or
    /// `deadline` has passed, whichever is first, and lets libsmb2 work. Clear
    /// `wakeup` before looking at what it announces, not after this returns.
    /// Returns whether the server has sent anything, a part of an answer included.
    ///
    /// A thrown error means that the connection is of no more use, and says why
    /// a connect failed. Look at the replies before believing it: they can
    /// arrive in the same pass that ends the socket.
    @discardableResult
    func service(until deadline: Double, or wakeup: SMBWakeup) throws(SMBError) -> Bool {
        guard let pointer else { throw SMBError(.connectionLost) }
        guard !isUnprotected else { throw SMBError(.unreachable) }
        var count = 0
        var wait: Int32 = -1
        guard let sockets = smb2_get_fds(pointer, &count, &wait), count > 0 else { throw ended }
        // libsmb2 only says how long to wait for each address. Remember when that
        // is over, or frequent wakeups would keep putting it off.
        let next = wait < 0 ? nil : nextAddress ?? SMBClock.now + Double(wait) / 1_000
        nextAddress = next

        let events = Int16(truncatingIfNeeded: smb2_which_events(pointer))
        var polled = (0..<count).map { pollfd(fd: sockets[$0], events: events, revents: 0) }
        polled.append(pollfd(fd: wakeup.descriptor, events: Int16(POLLIN), revents: 0))
        let limit = min(deadline, next ?? .infinity)
        if poll(&polled, nfds_t(polled.count), SMBClock.pollTimeout(until: limit)) < 0 {
            if errno == EINTR || errno == EAGAIN { return false }
            throw SMBError(.connectionLost, posixCode: errno)
        }
        var hasReceived = false
        for socket in polled.dropLast() where socket.revents != 0 {
            nextAddress = nil
            // libsmb2 would ignore it, and the next `poll` return at once again.
            if socket.revents & Int16(POLLNVAL) != 0 { throw SMBError(.connectionLost, posixCode: EBADF) }
            // It reads all there is, and the end of the stream is a failure.
            if smb2_service_fd(pointer, socket.fd, Int32(socket.revents)) < 0 { throw ended }
            if socket.revents & Int16(POLLIN) != 0 { hasReceived = true }
        }
        if let next = nextAddress, next <= SMBClock.now {
            nextAddress = nil
            if smb2_service_fd(pointer, -1, 0) < 0 { throw ended }
        }
        return hasReceived
    }

    /// libsmb2 closes the socket itself after a refused login, so the reason may
    /// be in the answer to the connect.
    private var ended: SMBError { connectError ?? SMBError(.connectionLost) }
}
