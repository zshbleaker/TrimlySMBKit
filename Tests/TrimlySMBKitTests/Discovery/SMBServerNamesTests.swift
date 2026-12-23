import Testing
@testable import TrimlySMBKit

@Suite("Names of nearby servers")
struct SMBServerNamesTests {
    @Test("a host is stripped of its zone, trailing dot, brackets and blanks")
    func sanitized() {
        #expect(SMBServerNames.sanitized("fe80::1%en0") == "fe80::1")
        #expect(SMBServerNames.sanitized("nas.local.") == "nas.local")
        #expect(SMBServerNames.sanitized("[2001:db8::1]") == "2001:db8::1")
        #expect(SMBServerNames.sanitized("  nas.local  ") == "nas.local")
    }

    @Test("only IPv6 literals and four plain numbers are addresses")
    func addresses() {
        #expect(SMBServerNames.isIPAddress("192.168.1.10"))
        #expect(SMBServerNames.isIPAddress("fe80::1"))
        #expect(!SMBServerNames.isIPAddress("nas.local"))
        #expect(!SMBServerNames.isIPAddress("01.2.3.4"))
        #expect(!SMBServerNames.isIPAddress("1.2.3"))
    }

    @Test("an announced name becomes a .local host name the way Apple derives one")
    func localHostName() {
        #expect(SMBServerNames.localHostName(for: "Alex's Mac mini") == "alexs-mac-mini.local")
        #expect(SMBServerNames.localHostName(for: "NAS") == "nas.local")
        #expect(SMBServerNames.localHostName(for: "already.local") == "already.local")
    }

    @Test("a resolved host name is preferred, a bare address gives way to the .local name")
    func preferredHost() {
        func preferred(_ resolved: String?) -> String {
            SMBServerNames.preferredHost(serviceName: "Home NAS", resolved: resolved)
        }
        #expect(preferred("media.lan.") == "media.lan")
        #expect(preferred("192.168.1.20") == "home-nas.local")
        #expect(preferred("fe80::1%en0") == "home-nas.local")
        #expect(preferred(nil) == "home-nas.local")
        #expect(preferred("") == "home-nas.local")
    }

    @Test("only a valid DNS label is tried as a host name")
    func candidateHostNames() {
        #expect(SMBServerNames.candidateHostNames("HOME") == ["home.local", "home"])
        #expect(SMBServerNames.candidateHostNames("PC-01") == ["pc-01.local", "pc-01"])
        #expect(SMBServerNames.candidateHostNames("bad name").isEmpty)
        #expect(SMBServerNames.candidateHostNames("-bad").isEmpty)
        #expect(SMBServerNames.candidateHostNames("").isEmpty)
    }
}
