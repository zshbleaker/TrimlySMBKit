import Foundation

/// Why something on a server did not work.
///
/// ``code`` is what to decide by. ``status`` and ``posixCode`` keep what lay
/// behind it, for logs and reports. No error carries a host, share, path or
/// user name.
public struct SMBError: Error, Hashable, Sendable {
    /// The kinds of failure.
    public enum Code: Hashable, Sendable, CaseIterable {
        /// The host is no usable name or address.
        case invalidHost
        /// The path is no valid ``SMBPath``.
        case invalidPath
        /// The server cannot be reached.
        case unreachable
        /// The server did not answer in time.
        case timedOut
        /// The connection, or what was open on it, is gone.
        case connectionLost
        /// The server refused the login.
        case authenticationFailed
        /// The login is fine, but not allowed to do this.
        case accessDenied
        /// The share does not exist, or this login may not use it.
        case shareUnavailable
        /// No such file or folder.
        case notFound
        /// A file was asked for and something else is there.
        case notAFile
        /// A symbolic link is in the way. Links are not followed.
        case symbolicLink
        /// Encryption is required and the server cannot provide it.
        case encryptionUnavailable
        /// The file is shorter than its attributes said.
        case truncated
        /// The path leads to another version of the file than the one that was
        /// opened. The open file is of no more use; open the path again, and use
        /// nothing that was read before together with what is read then.
        case fileChanged
        /// The client or file has been closed.
        case closed
        /// The task was cancelled.
        case cancelled
        /// Anything else; ``SMBError/status`` may say what.
        case failed
    }

    public let code: Code
    /// The server's NT status, when it sent one that says why.
    public let status: UInt32?
    /// The POSIX errno behind the failure, when there is one.
    public let posixCode: Int32?

    public init(_ code: Code, status: UInt32? = nil, posixCode: Int32? = nil) {
        self.code = code
        self.status = status
        self.posixCode = posixCode
    }

    /// Whether the same request may work on a new connection.
    public var isTransient: Bool {
        switch code {
        case .unreachable, .timedOut, .connectionLost: true
        default: false
        }
    }
}

extension SMBError: LocalizedError {
    /// One plain English sentence. Apps that show errors to people will want
    /// their own, localized text for each ``code``.
    public var errorDescription: String? {
        switch code {
        case .invalidHost: "The server address is not valid."
        case .invalidPath: "The path is not valid."
        case .unreachable: "The server cannot be reached."
        case .timedOut: "The server did not answer in time."
        case .connectionLost: "The connection to the server was lost."
        case .authenticationFailed: "The server did not accept the login."
        case .accessDenied: "The server denied access."
        case .shareUnavailable: "The shared folder is not available."
        case .notFound: "The file or folder was not found."
        case .notAFile: "The item is not a file."
        case .symbolicLink: "The path leads through a symbolic link, which is not followed."
        case .encryptionUnavailable: "The server does not support the required encryption."
        case .truncated: "The file is shorter than expected."
        case .fileChanged: "The file has changed on the server since it was opened."
        case .closed: "The connection has been closed."
        case .cancelled: "The operation was cancelled."
        case .failed: "The server could not complete the request."
        }
    }
}

extension SMBError: CustomStringConvertible {
    /// For logs: the code, the NT status in hex and the errno.
    public var description: String {
        var parts = ["\(code)"]
        if let status {
            let hex = String(status, radix: 16, uppercase: true)
            parts.append("status: 0x" + String(repeating: "0", count: max(8 - hex.count, 0)) + hex)
        }
        if let posixCode { parts.append("errno: \(posixCode)") }
        return "SMBError(\(parts.joined(separator: ", ")))"
    }
}
