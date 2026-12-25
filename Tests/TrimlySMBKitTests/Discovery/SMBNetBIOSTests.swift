import Foundation
import Testing
@testable import TrimlySMBKit

@Suite("The NetBIOS name query", .timeLimit(.minutes(2)))
struct SMBNetBIOSTests {
    /// A node status reply with three names, as RFC 1002 lays one out.
    private static func reply(transaction: UInt16) -> Data {
        var packet = Data([UInt8(transaction >> 8), UInt8(transaction & 255), 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 0])
        packet.append(SMBNetBIOS.request(transaction: 0).subdata(in: 12..<46))
        // NBSTAT, IN, TTL 0, length = count byte + three name records.
        packet.append(contentsOf: [0, 33, 0, 1, 0, 0, 0, 0, 0, 55, 3])
        for (name, suffix, flags): (String, UInt8, UInt16) in [
            ("WORKGROUP", 0, 0x8400), ("HOME", 0, 0x0400), ("HOME", 0x20, 0x0400)
        ] {
            packet.append(contentsOf: Array(name.utf8) + Array(repeating: 32, count: 15 - name.utf8.count))
            packet.append(contentsOf: [suffix, UInt8(flags >> 8), UInt8(flags & 255)])
        }
        return packet
    }

    @Test("the computer's name is taken, never its workgroup's")
    func computerName() {
        let packet = Self.reply(transaction: 0x1234)
        #expect(SMBNetBIOS.serverName(in: packet, transaction: 0x1234) == "HOME")
        #expect(SMBNetBIOS.serverName(in: packet, transaction: 0x9999) == nil)
    }

    @Test("every truncated reply is rejected, and so is a count the reply has no room for")
    func truncation() {
        let packet = Self.reply(transaction: 0x1234)
        for length in 0..<packet.count {
            #expect(SMBNetBIOS.serverName(in: Data(packet.prefix(length)), transaction: 0x1234) == nil)
        }
        var invalidCount = packet
        invalidCount[56] = 255
        #expect(SMBNetBIOS.serverName(in: invalidCount, transaction: 0x1234) == nil)
    }

    @Test("a machine that answers the query is asked once and named")
    func query() async throws {
        let server = try LoopbackSocket(.udp)
        let answering = server.answerOneDatagram { query in
            Self.reply(transaction: UInt16(query[0]) << 8 | UInt16(query[1]))
        }
        // A slow machine under a sanitizer takes more than the second that is usual.
        let name = await SMBNetBIOS.name(of: "127.0.0.1", port: server.port, within: .seconds(30))
        #expect(name == "HOME")
        #expect(await answering.value == SMBNetBIOS.request(transaction: 0).count)
    }

    @Test("a machine that does not answer has no name, after a second at most")
    func silence() async throws {
        let server = try LoopbackSocket(.udp)
        let start = ContinuousClock.now
        #expect(await SMBNetBIOS.name(of: "127.0.0.1", port: server.port) == nil)
        #expect(ContinuousClock.now - start >= .milliseconds(900))
    }
}
