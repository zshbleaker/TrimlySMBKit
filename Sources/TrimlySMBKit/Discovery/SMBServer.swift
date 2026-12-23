/// A server somewhere on the local network, as ``SMBServerBrowser`` found it.
public struct SMBServer: Identifiable, Hashable, Sendable {
    /// Tells the entries of one search apart, for lists. Not something to keep:
    /// another interface or address gives the same machine another one.
    public var id: String
    /// What to call it in front of people: the announced name, else its
    /// NetBIOS name, else its address.
    public var name: String
    /// What to connect to. A host name where one is known (resolved, derived
    /// from the announced name the way Apple derives it, or checked to lead to
    /// the address), otherwise the address.
    public var host: String
    /// `nil` when the server's announcement could not be resolved; SMB's usual
    /// 445 applies then.
    public var port: UInt16?
    /// The address it answered on, when known.
    public var address: String?

    public init(id: String, name: String, host: String, port: UInt16? = nil, address: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.address = address
    }
}
