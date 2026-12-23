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
    /// How long a read waits while the connection delivers nothing.
    ///
    /// 150 seconds on tvOS, 40 elsewhere. A read may have to connect first, and
    /// may be tried once more on a new connection, so this is more than twice
    /// ``connectTimeout`` and ``requestTimeout`` together.
    ///
    /// The time starts with the call, and anew whenever the connection delivers
    /// bytes, to this read or to another one. So a read of any size can finish
    /// on a slow connection, and so can one that waits in line behind many
    /// others. When nothing arrives any more, all of them end.
    ///
    /// A read that is not answered while others are ends sooner, by
    /// ``requestTimeout``.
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
    /// How long a read waits while the connection delivers nothing.
    ///
    /// 40 seconds, and 150 on tvOS. A read may have to connect first, and may be
    /// tried once more on a new connection, so this is more than twice
    /// ``connectTimeout`` and ``requestTimeout`` together.
    ///
    /// The time starts with the call, and anew whenever the connection delivers
    /// bytes, to this read or to another one. So a read of any size can finish
    /// on a slow connection, and so can one that waits in line behind many
    /// others. When nothing arrives any more, all of them end.
    ///
    /// A read that is not answered while others are ends sooner, by
    /// ``requestTimeout``.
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
    ///
    /// A read is cut into requests of 256 KiB, and into ones of 64 KiB on a link
    /// that has turned out too slow to bring that much in this time. So the
    /// default is enough for links from about 16 KB/s on.
    ///
    /// Listings and attributes have this time from the last sign of life: it
    /// starts anew whenever a part of the answer arrives. So a long folder can be
    /// listed over a slow link, and one that gets stuck halfway ends.
    public var requestTimeout: Duration = .seconds(8)

    public init() {}
}
