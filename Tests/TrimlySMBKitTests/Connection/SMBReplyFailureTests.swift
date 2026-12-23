import Foundation
import Testing
@testable import TrimlySMBKit

/// The statuses are what libsmb2 hands its callbacks: the negated errno beside
/// the server's own code.
@Suite("SMB reply failures")
struct SMBReplyFailureTests {
    @Test("a file's own error stays with its request")
    func aFilesOwnErrorStaysWithItsRequest() {
        let damaged = SMBReplyFailure(status: -EIO, ntStatus: 0xC000_0185) // IO_DEVICE_ERROR
        #expect(damaged == .request(SMBError(.failed, status: 0xC000_0185, posixCode: EIO)))
        let locked = SMBReplyFailure(status: -EDEADLK, ntStatus: 0xC000_0054) // FILE_LOCK_CONFLICT
        #expect(locked == .request(SMBError(.failed, status: 0xC000_0054, posixCode: EDEADLK)))
        // Even one that would be retried for a connection.
        let slow = SMBReplyFailure(status: -ETIMEDOUT, ntStatus: 0xC000_00B5) // IO_TIMEOUT
        #expect(slow == .request(SMBError(.timedOut, status: 0xC000_00B5, posixCode: ETIMEDOUT)))
    }

    @Test("a handle the server forgot is reopened")
    func aHandleTheServerForgotIsReopened() {
        #expect(SMBReplyFailure(status: -ENETRESET, ntStatus: 0xC000_0128) == .handle) // FILE_CLOSED
        #expect(SMBReplyFailure(status: -EBADF, ntStatus: 0xC000_0008) == .handle) // INVALID_HANDLE
    }

    @Test("a lost login or share concerns the whole connection")
    func aLostLoginOrShareConcernsTheConnection() {
        #expect(SMBReplyFailure(status: -EIO, ntStatus: 0xC000_0203) == .connection) // USER_SESSION_DELETED
        #expect(SMBReplyFailure(status: -EIO, ntStatus: 0xC000_035C) == .connection) // NETWORK_SESSION_EXPIRED
        // The same errno as a dropped handle.
        #expect(SMBReplyFailure(status: -ENETRESET, ntStatus: 0xC000_00C9) == .connection) // NETWORK_NAME_DELETED
    }

    /// LOGON_FAILURE, WRONG_PASSWORD, ACCOUNT_LOCKED_OUT, PASSWORD_MUST_CHANGE,
    /// ACCOUNT_RESTRICTION, INVALID_LOGON_HOURS, INVALID_WORKSTATION,
    /// PASSWORD_EXPIRED, ACCOUNT_DISABLED, ACCOUNT_EXPIRED, LOGON_TYPE_NOT_GRANTED.
    @Test("a refused login is a login problem, whatever errno libsmb2 gives it", arguments: [
        0xC000_006D, 0xC000_006A, 0xC000_0234, 0xC000_0224, 0xC000_006E, 0xC000_006F,
        0xC000_0070, 0xC000_0071, 0xC000_0072, 0xC000_0193, 0xC000_015B,
    ] as [UInt32])
    func refusedLogins(ntStatus: UInt32) {
        let error = SMBError(ntStatus: ntStatus)
        #expect(error.code == .authenticationFailed)
        #expect(error.status == ntStatus)
        #expect(!error.isTransient)
    }

    @Test("a refused login is not a refused port")
    func aRefusedLoginIsNotARefusedPort() {
        // libsmb2 reports both as ECONNREFUSED. Only the port may be tried again.
        let login = SMBError(status: -ECONNREFUSED, ntStatus: 0xC000_006D) // LOGON_FAILURE
        #expect(login.code == .authenticationFailed)
        let port = SMBError(status: -ECONNREFUSED, ntStatus: 0)
        #expect(port == SMBError(.unreachable, posixCode: ECONNREFUSED))
        #expect(port.isTransient)
    }

    @Test("errno decides when the server's code says nothing more", arguments: [
        (ENOENT, SMBError.Code.notFound), (ENODEV, .notFound),
        (EACCES, .accessDenied), (EPERM, .accessDenied), (EAUTH, .accessDenied),
        (ETIMEDOUT, .timedOut),
        (EHOSTUNREACH, .unreachable), (EHOSTDOWN, .unreachable), (ENETUNREACH, .unreachable),
        (ENETDOWN, .unreachable), (ECONNREFUSED, .unreachable),
        (ECONNRESET, .connectionLost), (ECONNABORTED, .connectionLost), (ENOTCONN, .connectionLost),
        (EPIPE, .connectionLost), (ESTALE, .connectionLost),
        (ECANCELED, .cancelled), (EISDIR, .notAFile), (ENOLINK, .symbolicLink),
        // Encryption only explains these while connecting.
        (ENOTSUP, .failed), (EPROTONOSUPPORT, .failed),
        (EIO, .failed), (ENOTDIR, .failed),
        // Not an errno at all.
        (9_999, .connectionLost),
    ])
    func errnoTable(posix: Int32, code: SMBError.Code) {
        let error = SMBError(status: -posix, ntStatus: 0)
        #expect(error == SMBError(code, posixCode: posix))
        // libsmb2 sometimes hands an errno over as a positive number.
        #expect(SMBError(status: posix, ntStatus: 0) == error)
    }

    @Test("a server's code alone goes through libsmb2's errno table")
    func serverCodeAlone() {
        #expect(SMBError(ntStatus: 0x8000_002D).code == .symbolicLink) // STOPPED_ON_SYMLINK
        #expect(SMBError(ntStatus: 0xC000_0022).code == .accessDenied) // ACCESS_DENIED
        #expect(SMBError(ntStatus: 0xC000_0034).code == .notFound) // OBJECT_NAME_NOT_FOUND
        #expect(SMBError(ntStatus: 0xC000_00BA).code == .notAFile) // FILE_IS_A_DIRECTORY
    }

    private func connectCode(
        _ status: Int32?, _ handshake: SMBHandshake, ntStatus: UInt32 = 0, encrypted: Bool = false
    ) -> SMBError.Code? {
        SMBReplyFailure.connectError(
            status: status, ntStatus: ntStatus, handshake: handshake, encrypted: encrypted
        )?.code
    }

    /// When the last address cannot even be tried, libsmb2 says EIO.
    @Test(
        "a server that never answered is unreachable",
        arguments: [EIO, -ECONNREFUSED, -EACCES, -ETIMEDOUT], [false, true]
    )
    func aServerThatNeverAnsweredIsUnreachable(status: Int32, encrypted: Bool) {
        #expect(connectCode(status, SMBHandshake(), encrypted: encrypted) == .unreachable)
        #expect(connectCode(nil, SMBHandshake(), encrypted: encrypted) == .unreachable)
    }

    @Test("access denied is about the share once the login is accepted")
    func accessDeniedIsAboutTheShareOnceTheLoginIsAccepted() {
        let denied: UInt32 = 0xC000_0022 // ACCESS_DENIED
        let accepted = SMBHandshake(dialect: 0x0311, reachedShare: true)
        #expect(connectCode(-EACCES, SMBHandshake(dialect: 0x0311), ntStatus: denied) == .authenticationFailed)
        #expect(connectCode(-EACCES, accepted, ntStatus: denied) == .shareUnavailable)
        #expect(connectCode(-ECONNREFUSED, accepted, ntStatus: 0xC000_006D) == .shareUnavailable)
    }

    @Test("a share that does not exist is unavailable")
    func aMissingShare() {
        let badName: UInt32 = 0xC000_00CC // BAD_NETWORK_NAME
        let error = SMBReplyFailure.connectError(
            status: -ENOENT, ntStatus: badName,
            handshake: SMBHandshake(dialect: 0x0210, reachedShare: true), encrypted: false
        )
        #expect(error == SMBError(.shareUnavailable, status: badName, posixCode: ENOENT))
    }

    @Test("a connect that succeeded is no error")
    func success() {
        #expect(connectCode(0, SMBHandshake(dialect: 0x0311, reachedShare: true)) == nil)
        #expect(connectCode(0, SMBHandshake(), encrypted: true) == nil)
    }

    @Test("encryption that cannot be had is named as the reason")
    func encryptionUnavailable() {
        let old = SMBHandshake(dialect: 0x0210)
        #expect(connectCode(-EACCES, old, encrypted: true) == .encryptionUnavailable)
        #expect(connectCode(nil, old, encrypted: true) == .encryptionUnavailable)
        let new = SMBHandshake(dialect: 0x0311)
        #expect(connectCode(-EIO, new, encrypted: true) == .encryptionUnavailable)
        #expect(connectCode(-EIO, new) == .failed)
        #expect(connectCode(-ENOTSUP, new) == .encryptionUnavailable)
        #expect(connectCode(-EPROTONOSUPPORT, new) == .encryptionUnavailable)
    }

    /// Some servers encrypt without having named a cipher, so its absence only
    /// explains a connection that has already failed.
    @Test("a missing cipher explains only a connection that ended")
    func aMissingCipherExplainsOnlyAConnectionThatEnded() {
        let silent = SMBHandshake(dialect: 0x0311, lacksCipher: true)
        #expect(connectCode(0, silent, encrypted: true) == nil)
        #expect(connectCode(nil, silent, encrypted: true) == .encryptionUnavailable)
        #expect(connectCode(nil, silent) == nil)
        #expect(connectCode(nil, SMBHandshake(dialect: 0x0311), encrypted: true) == nil)
        #expect(connectCode(-ECONNREFUSED, silent, ntStatus: 0xC000_006D, encrypted: true) == .authenticationFailed)
    }
}
