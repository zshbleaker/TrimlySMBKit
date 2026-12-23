import Foundation
internal import SMB2

/// How far a connect got.
struct SMBHandshake {
    /// 0 until the server has answered the negotiation.
    var dialect: UInt16 = 0
    /// The last answer was about the share, so the login was accepted.
    var reachedShare = false
    /// The login is done, and the server named no cipher for what follows it.
    var lacksCipher = false
}

/// What one failed reply means for everything else on its socket.
enum SMBReplyFailure: Equatable {
    /// Only this request failed: a damaged sector, a locked range, no access.
    case request(SMBError)
    /// The server no longer knows the file handle. A new CREATE may work.
    case handle
    /// The login or the share is gone, so every other request fails as well.
    case connection

    /// `status` is libsmb2's negated errno, `ntStatus` the server's own code.
    /// errno alone puts a dropped handle and a dropped share together.
    init(status: Int32, ntStatus: UInt32) {
        switch ntStatus {
        // The last is NETWORK_SESSION_EXPIRED, which libsmb2 has no name for.
        case UInt32(SMB2_STATUS_USER_SESSION_DELETED), UInt32(SMB2_STATUS_NETWORK_NAME_DELETED), 0xC000_035C:
            self = .connection
        default:
            switch POSIXErrorCode(rawValue: Int32(clamping: status.magnitude)) {
            case .ENETRESET?, .EBADF?: self = .handle // FILE_CLOSED, INVALID_HANDLE
            default: self = .request(SMBError(status: status, ntStatus: ntStatus))
            }
        }
    }

    /// Why a connect failed, or `nil` if it did not.
    ///
    /// `status` is `nil` for a connection that ended without an answer; a `nil`
    /// result then means that nothing explains it. `encrypted` says that
    /// encryption was required.
    static func connectError(
        status: Int32?, ntStatus: UInt32, handshake: SMBHandshake, encrypted: Bool
    ) -> SMBError? {
        guard status != 0 else { return nil }
        let errno = status.map { Int32(clamping: $0.magnitude) }
        func failure(_ code: SMBError.Code) -> SMBError {
            SMBError(code, status: ntStatus == 0 ? nil : ntStatus, posixCode: errno)
        }
        // No server has said anything yet, whatever libsmb2 calls it.
        if handshake.dialect == 0 { return failure(.unreachable) }
        // SMB 2 has no encryption, and libsmb2 calls that EACCES.
        if encrypted, handshake.dialect < UInt16(SMB2_VERSION_0300.rawValue) { return failure(.encryptionUnavailable) }
        guard let status else {
            // Such a server hangs up on the first encrypted request.
            return encrypted && handshake.lacksCipher ? failure(.encryptionUnavailable) : nil
        }
        if errno == ENOTSUP || errno == EPROTONOSUPPORT { return failure(.encryptionUnavailable) }
        let error = SMBError(status: status, ntStatus: ntStatus)
        switch error.code {
        // A missing or forbidden share is not a file or a login problem.
        case .notFound:
            return failure(.shareUnavailable)
        // Refused before the share came up, whatever the reason, is a login.
        case .accessDenied, .authenticationFailed:
            return failure(handshake.reachedShare ? .shareUnavailable : .authenticationFailed)
        case .failed:
            return encrypted ? failure(.encryptionUnavailable) : error
        default:
            return error
        }
    }
}

extension SMBReply {
    /// `nil` also without an answer.
    var failure: SMBReplyFailure? {
        guard let status, status < 0 else { return nil }
        return SMBReplyFailure(status: status, ntStatus: ntStatus)
    }
}
