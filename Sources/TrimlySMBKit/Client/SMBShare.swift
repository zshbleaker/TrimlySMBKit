/// A share a server offers.
public struct SMBShare: Hashable, Sendable {
    /// The name, which is the first component of every ``SMBPath`` inside it.
    public let name: String
    /// The server's description of the share, empty when it has none.
    public let comment: String

    public init(name: String, comment: String = "") {
        self.name = name
        self.comment = comment
    }
}
