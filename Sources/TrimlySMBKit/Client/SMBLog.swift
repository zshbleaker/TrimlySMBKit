import os

/// Where the library writes what it does.
///
/// Messages hold short identifiers, offsets, status codes and durations, and
/// never a host, share, path or user name, so they are safe to keep and to
/// send along with a bug report.
public struct SMBLog: Sendable {
    /// How much a message matters.
    public enum Level: Hashable, Sendable, Comparable {
        case debug
        case info
        case warning
        case error
    }

    /// Messages below this level are dropped before they are built.
    public var minimumLevel: Level
    private let handler: (@Sendable (Level, String) -> Void)?

    /// Passes messages to `handler`, which may be called on any thread and must
    /// return quickly.
    public init(minimumLevel: Level = .info, handler: @escaping @Sendable (Level, String) -> Void) {
        self.minimumLevel = minimumLevel
        self.handler = handler
    }

    private init() {
        minimumLevel = .error
        handler = nil
    }

    /// The unified logging system, subsystem `TrimlySMBKit`. Warnings are
    /// written at the default level.
    public static let system: SMBLog = {
        let logger = Logger(subsystem: "TrimlySMBKit", category: "smb")
        return SMBLog { level, message in
            let type: OSLogType = switch level {
            case .debug: .debug
            case .info: .info
            case .warning: .default
            case .error: .error
            }
            // Public: see the type's promise about what messages hold.
            logger.log(level: type, "\(message, privacy: .public)")
        }
    }()

    /// Writes nothing.
    public static let disabled = SMBLog()

    func log(_ level: Level, _ message: @autoclosure () -> String) {
        guard let handler, level >= minimumLevel else { return }
        handler(level, message())
    }
}
