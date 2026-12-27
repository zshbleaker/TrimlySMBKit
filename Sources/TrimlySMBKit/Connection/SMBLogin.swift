import Darwin
import Foundation
import Synchronization

/// What all connections of one client share: where to sign in, as whom and how.
///
/// Two logins never share a connection, even with equal contents, so compare
/// them by ``id``.
final class SMBLogin: Sendable {
    let id = UUID()
    /// In lower case and without the brackets of an IPv6 address.
    let host: String
    let port: UInt16
    /// The host and port as libsmb2 takes them, `nil` when the host is no name
    /// or address.
    let server: String?
    /// Whether the host is a name. An address is not looked up, so connecting to
    /// it cannot block.
    let needsLookup: Bool
    let credentials: SMBCredentials
    let configuration: SMBConfiguration
    /// Not the pool: a connection keeps its login, and must not keep the pool.
    let log: SMBLog
    private let closed = Atomic(false)

    init(
        host: String, port: UInt16, credentials: SMBCredentials,
        configuration: SMBConfiguration, log: SMBLog
    ) {
        let endpoint = Self.endpoint(host, port: port)
        self.host = endpoint.host
        self.port = port
        needsLookup = endpoint.needsLookup
        server = endpoint.server
        self.credentials = credentials
        self.configuration = configuration
        self.log = log
    }

    /// Never reset. Whoever may be waiting has to be woken after ``close()``, and
    /// looks here before waiting again.
    var isClosed: Bool { closed.load(ordering: .acquiring) }

    func close() { closed.store(true, ordering: .releasing) }

    var requiresEncryption: Bool { configuration.encryption == .required }

    /// Whether the host may have several addresses on networks of very different
    /// speed, which is so for a server that publishes its own name.
    var hasUnequalAddresses: Bool {
        host.hasSuffix(".local") || host.hasSuffix(".local.") || host == "localhost"
    }

    fileprivate static func endpoint(_ host: String, port: UInt16) -> (host: String, needsLookup: Bool, server: String?) {
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]"), host.contains(":") { host = String(host.dropFirst().dropLast()) }
        let isAddress = Self.isAddress(host)
        let server: String? = if host.contains(":") {
            isAddress ? "[\(host)]:\(port)" : nil
        } else {
            Self.encoded(host).map { "\($0):\(port)" }
        }
        return (host, !isAddress, server)
    }

    private static func isAddress(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var addresses: UnsafeMutablePointer<addrinfo>?
        defer { if let addresses { freeaddrinfo(addresses) } }
        return getaddrinfo(host, nil, &hints, &addresses) == 0
    }

    /// The name with letters outside ASCII written as IDNA does, `nil` when no
    /// URL could hold it.
    private static func encoded(_ host: String) -> String? {
        guard !host.contains(where: { "%[]".contains($0) }) else { return nil }
        var url = URLComponents()
        url.scheme = "smb"
        url.host = host
        guard let encoded = url.url?.host(), !encoded.isEmpty else { return nil }
        return encoded
    }
}

extension SMBClient {
    /// Checks the host field alone using the login rules, without DNS or a connection.
    public static func isValidHost(_ host: String) -> Bool {
        SMBLogin.endpoint(host, port: 445).server != nil
    }
}
