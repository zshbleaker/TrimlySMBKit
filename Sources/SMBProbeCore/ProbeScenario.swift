import TrimlySMBKit

/// The measurements, in the order they run. Each stands for something a media
/// app does with a server.
public enum ProbeScenario: String, CaseIterable, Codable, Sendable {
    /// From a new client to the first byte of a file, several times.
    case connect
    /// Reading a file in order, as fast as it goes.
    case sequential
    /// Small reads all over a file, one at a time and then 16 at a time.
    case random
    /// A read at a new place while the file is being read ahead, as after a jump
    /// in a player.
    case seek
    /// A player that always wants more, beside thumbnails being made.
    case mixed
    /// The beginnings of up to 20 files of one folder at once.
    case files
    /// Playing a file at a given bit rate, without decoding it.
    case playback
}

/// The server to measure, and whom to sign in as.
public struct ProbeServer: Sendable {
    public var host: String
    public var port: UInt16
    public var credentials: SMBCredentials
    public var log: SMBLog

    public init(host: String, port: UInt16 = 445, credentials: SMBCredentials, log: SMBLog = .disabled) {
        self.host = host
        self.port = port
        self.credentials = credentials
        self.log = log
    }
}

/// How to measure. Results of different settings do not compare.
public struct ProbeSettings: Codable, Hashable, Sendable {
    /// How long each scenario measures, in seconds.
    public var seconds: Double
    /// What `playback` consumes, in Mbit/s.
    public var megabitsPerSecond: Double
    /// Whether encryption is required.
    public var encrypted: Bool
    /// Where the scattered reads go: the same seed reads the same places.
    public var seed: UInt64

    public init(
        seconds: Double = 10, megabitsPerSecond: Double = 100, encrypted: Bool = false, seed: UInt64 = 1
    ) {
        self.seconds = seconds
        self.megabitsPerSecond = megabitsPerSecond
        self.encrypted = encrypted
        self.seed = seed
    }
}
