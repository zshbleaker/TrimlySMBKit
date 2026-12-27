import Testing
@testable import TrimlySMBKit

@Suite("SMB login")
struct SMBLoginTests {
    @Test("names and addresses become what libsmb2 takes", arguments: [
        ("nas.local", "nas.local:445", true), ("NAS", "nas:445", true), ("my_nas", "my_nas:445", true),
        ("192.168.1.2", "192.168.1.2:445", false),
        ("::1", "[::1]:445", false), ("[::1]", "[::1]:445", false), ("fe80::1%lo0", "[fe80::1%lo0]:445", false),
        ("B\u{fc}ro.local", "xn--bro-hoa.local:445", true),
    ])
    func hosts(host: String, server: String, needsLookup: Bool) {
        let login = SMBLogin.test(host: host, port: 445)
        #expect(SMBClient.isValidHost(host))
        #expect(login.server == server)
        #expect(login.needsLookup == needsLookup)
    }

    @Test("what is no host is refused", arguments: [
        "", " ", "a b", "nas:445", "a/b", "a\\b", "smb://nas", "me@nas", "nas?x", "nas#x", "a%20b", "[nas]", "1::2::3", "a\0b",
    ])
    func noHosts(host: String) throws {
        let login = SMBLogin.test(host: host)
        #expect(!SMBClient.isValidHost(host))
        #expect(login.server == nil)
        #expect(throws: SMBError(.invalidHost)) { _ = try SMBContext(login, share: "share") }
    }

    @Test("a server that publishes its own name may have unequal addresses", arguments: [
        ("nas.local", true), ("NAS.local.", true), ("localhost", true), ("nas.example.com", false), ("127.0.0.1", false),
    ])
    func unequalAddresses(host: String, expected: Bool) {
        #expect(SMBLogin.test(host: host).hasUnequalAddresses == expected)
    }

    @Test("a user name with two backslashes cannot sign in")
    func impossibleUser() {
        let login = SMBLogin(
            host: "nas", port: 445, credentials: SMBCredentials(user: "a\\b\\c", password: ""),
            configuration: SMBConfiguration(), log: .disabled
        )
        #expect(throws: SMBError(.authenticationFailed)) { _ = try SMBContext(login, share: "share") }
    }

    @Test("a pool allows at least one connection")
    func poolLimits() {
        #expect(SMBConnectionPool(maximumConnectionsPerServer: 0).maximumConnectionsPerServer == 1)
        #expect(SMBConnectionPool.shared.maximumConnectionsPerServer == 4)
        #expect(SMBConnectionPool.shared.idleTimeout == .seconds(45))
    }
}
