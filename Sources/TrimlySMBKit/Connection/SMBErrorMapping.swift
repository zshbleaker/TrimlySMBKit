import Foundation
internal import SMB2

extension SMBError {
    /// What a failed libsmb2 call means. `status` is its negated errno, though
    /// some arrive positive, and `ntStatus` the server's own code, 0 for none.
    ///
    /// Encryption is not told apart here: see
    /// ``SMBReplyFailure/connectError(status:ntStatus:handshake:encrypted:)``.
    init(status: Int32, ntStatus: UInt32) {
        let errno = Int32(clamping: status.magnitude)
        let code: Code
        switch ntStatus {
        case UInt32(SMB2_STATUS_LOGON_FAILURE), UInt32(SMB2_STATUS_WRONG_PASSWORD),
             UInt32(SMB2_STATUS_ACCOUNT_LOCKED_OUT), UInt32(SMB2_STATUS_PASSWORD_MUST_CHANGE),
             UInt32(SMB2_STATUS_ACCOUNT_RESTRICTION), UInt32(SMB2_STATUS_INVALID_LOGON_HOURS),
             UInt32(SMB2_STATUS_INVALID_WORKSTATION), UInt32(SMB2_STATUS_PASSWORD_EXPIRED),
             UInt32(SMB2_STATUS_ACCOUNT_DISABLED), UInt32(SMB2_STATUS_ACCOUNT_EXPIRED),
             UInt32(SMB2_STATUS_LOGON_TYPE_NOT_GRANTED):
            // By errno some of these are a refused port, which is retried, and
            // a wrong password must not be.
            code = .authenticationFailed
        default:
            code = POSIXErrorCode(rawValue: errno).map(Self.code) ?? .connectionLost
        }
        self.init(code, status: ntStatus == 0 ? nil : ntStatus, posixCode: errno)
    }

    /// For a server's code that libsmb2 hands over without an errno.
    init(ntStatus: UInt32) {
        self.init(status: -nterror_to_errno(ntStatus), ntStatus: ntStatus)
    }

    private static func code(_ errno: POSIXErrorCode) -> Code {
        switch errno {
        case .ENOENT, .ENODEV: .notFound
        case .EACCES, .EPERM, .EAUTH: .accessDenied
        case .ETIMEDOUT: .timedOut
        case .EHOSTUNREACH, .EHOSTDOWN, .ENETUNREACH, .ENETDOWN, .ECONNREFUSED: .unreachable
        // ESTALE: the server no longer accepts a handle it gave out.
        case .ECONNRESET, .ECONNABORTED, .ENOTCONN, .EPIPE, .ESTALE: .connectionLost
        case .ECANCELED: .cancelled
        case .EISDIR: .notAFile
        case .ENOLINK: .symbolicLink
        default: .failed
        }
    }
}
