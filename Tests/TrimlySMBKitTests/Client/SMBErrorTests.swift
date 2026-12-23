import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("SMB errors")
struct SMBErrorTests {
    @Test("only a lost or missing connection is worth another try")
    func transient() {
        let transient = SMBError.Code.allCases.filter { SMBError($0).isTransient }
        #expect(transient == [.unreachable, .timedOut, .connectionLost])
    }

    @Test("every code has a sentence of its own", arguments: SMBError.Code.allCases)
    func sentences(code: SMBError.Code) throws {
        let error = SMBError(code)
        let sentence = try #require(error.errorDescription)
        #expect(sentence.hasSuffix("."))
        #expect((error as any Error).localizedDescription == sentence)
        #expect(SMBError.Code.allCases.filter { SMBError($0).errorDescription == sentence } == [code])
    }

    @Test("the log description keeps the code, the server's status and errno")
    func logDescription() {
        #expect(SMBError(.notFound).description == "SMBError(notFound)")
        let denied = SMBError(.accessDenied, status: 0xC000_0022, posixCode: 13)
        #expect(denied.description == "SMBError(accessDenied, status: 0xC0000022, errno: 13)")
        #expect("\(SMBError(.failed, status: 5))" == "SMBError(failed, status: 0x00000005)")
    }
}
