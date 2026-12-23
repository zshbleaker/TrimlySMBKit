/// How a client talks to its server. The defaults suit the platform; change
/// only what needs to differ.
///
/// ```swift
/// var configuration = SMBConfiguration()
/// configuration.encryption = .required
/// ```
public struct SMBConfiguration: Hashable, Sendable {
    /// When to encrypt what goes over the network.
    public enum Encryption: Hashable, Sendable {
        /// Encrypt when the server or the share demands it.
        case whenServerRequires
        /// Encrypt always, and refuse a server that cannot with
        /// ``SMBError/Code/encryptionUnavailable``. One that speaks no SMB 3 is
        /// refused before the login. One that speaks SMB 3 and still cannot
        /// encrypt may only be found out after the login. Nothing that follows
        /// the login is sent unencrypted.
        case required
    }

    public var encryption: Encryption = .whenServerRequires

    #if os(tvOS)
    /// The time for the name lookup and the handshake of one connection.
    ///
    /// 60 seconds on tvOS, 10 elsewhere. A sleeping NAS can take 40 seconds to
    /// accept a connection from an Apple TV, and giving up just before it would
    /// have answered helps nobody. A person with a phone or a Mac is better
    /// served by hearing of a dead address soon.
    public var connectTimeout: Duration = .seconds(60)
    /// The time a read may take without getting on.
    ///
    /// 150 seconds on tvOS, 40 elsewhere. A read may have to connect first, and
    /// may be tried once more on a new connection, so this is more than twice
    /// ``connectTimeout`` and ``requestTimeout`` together.
    ///
    /// For a read of up to 256 KiB this is the time from the call to the last
    /// byte. Larger reads are sent in blocks of 256 KiB, and each block has this
    /// time from the moment the one before it was sent. So a read of any size
    /// can finish on a slow connection, and one that gets nowhere ends.
    public var readTimeout: Duration = .seconds(150)
    /// Whether opening an ``SMBItem`` also connects and opens the file on the
    /// server, instead of leaving both to the first read. Opening an ``SMBPath``
    /// always does.
    ///
    /// On by default on tvOS only, where a slow handshake would otherwise eat
    /// into the time a media player allows for its first bytes.
    public var opensFilesEagerly = true
    #else
    /// The time for the name lookup and the handshake of one connection.
    ///
    /// 10 seconds, and 60 on tvOS. A sleeping NAS can take 40 seconds to accept
    /// a connection from an Apple TV, and giving up just before it would have
    /// answered helps nobody. A person with a phone or a Mac is better served by
    /// hearing of a dead address soon.
    public var connectTimeout: Duration = .seconds(10)
    /// The time a read may take without getting on.
    ///
    /// 40 seconds, and 150 on tvOS. A read may have to connect first, and may be
    /// tried once more on a new connection, so this is more than twice
    /// ``connectTimeout`` and ``requestTimeout`` together.
    ///
    /// For a read of up to 256 KiB this is the time from the call to the last
    /// byte. Larger reads are sent in blocks of 256 KiB, and each block has this
    /// time from the moment the one before it was sent. So a read of any size
    /// can finish on a slow connection, and one that gets nowhere ends.
    public var readTimeout: Duration = .seconds(40)
    /// Whether opening an ``SMBItem`` also connects and opens the file on the
    /// server, instead of leaving both to the first read. Opening an ``SMBPath``
    /// always does.
    ///
    /// On by default on tvOS only, where a slow handshake would otherwise eat
    /// into the time a media player allows for its first bytes.
    public var opensFilesEagerly = false
    #endif

    /// The time a server has to answer one request on an open connection.
    ///
    /// A disk that has spun down needs a few seconds, so much less than the
    /// default of 8 would drop connections that work. When a connection answers
    /// other reads, one that is not answered is given twice this time, before the
    /// connection is replaced for all of them.
    public var requestTimeout: Duration = .seconds(8)

    public init() {}
}
