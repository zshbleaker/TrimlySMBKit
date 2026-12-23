import Testing
@testable import TrimlySMBKit

@Suite("The list of nearby servers")
struct SMBServerListTests {
    private func server(
        _ id: String, _ name: String, _ host: String, port: UInt16? = 445, address: String? = nil
    ) -> SMBServer {
        SMBServer(id: id, name: name, host: host, port: port, address: address)
    }

    private func scanned(_ address: String) -> SMBServer {
        server("smb-\(address)", address, address, address: address)
    }

    // MARK: One entry per machine

    @Test("an announced server and the scan's hit at its address are one entry")
    func mergesAddresses() {
        let announced = server("announced", "Office PC", "office.local", address: "192.168.1.89")
        let duplicate = server("ip", "192.168.1.89", "192.168.1.89")
        let other = server("other", "Studio PC", "192.168.1.90")
        let entries = SMBServerList.merged([announced, duplicate, other, duplicate])
        #expect(entries.map(\.id) == ["announced", "other"])
    }

    @Test("a link-local IPv6 announcement and the scan's IPv4 hit for one NAS are one entry")
    func linkLocalIPv6MergesWithScannedIPv4() {
        let announced = server(
            "announced", "Home NAS", "home-nas.local", address: "fe80::1c2b:3d4e:5f60:7182"
        )
        let hit = server("smb-192.168.1.20", "HOME-NAS", "home-nas.local", address: "192.168.1.20")
        #expect(SMBServerList.merged([announced, hit]) == [announced], "the earlier one represents the machine")
    }

    @Test("a scan hit without a checked host name merges by its NetBIOS name")
    func netBIOSNameMergesWithAnnouncedName() {
        let announced = server("announced", "Home NAS", "home-nas.local", address: "fe80::1%en0")
        let hit = server("smb-192.168.1.20", "HOME-NAS", "192.168.1.20", address: "192.168.1.20")
        #expect(SMBServerList.merged([announced, hit]).count == 1)
    }

    @Test("one service on two interfaces is one entry although each answers on its own address")
    func twoInterfacesOneService() {
        let ethernet = server("a-4", "Studio Mac", "studio-mac.local", address: "192.168.1.30")
        let wifi = server("a-6", "Studio Mac", "studio-mac.local", address: "192.168.1.31")
        #expect(SMBServerList.merged([ethernet, wifi]).count == 1)
    }

    @Test("spellings of one address compare equal: case, zone, IPv4-mapped IPv6")
    func addressSpellings() {
        let plain = server("a", "192.168.1.40", "192.168.1.40")
        let mapped = server("b", "x", "x-box", address: "::ffff:192.168.1.40")
        let upper = server("c", "c", "fe80::ABCD", address: "fe80::ABCD%en0")
        let lower = server("d", "d", "d-box", address: "FE80::abcd%en1")
        #expect(SMBServerList.merged([plain, mapped, upper, lower]).count == 2)
    }

    @Test("different machines, different ports and bare addresses stay apart")
    func distinctServersStayApart() {
        let entries = SMBServerList.merged([
            server("a", "Alpha", "alpha.local", address: "192.168.1.50"),
            server("b", "Beta", "beta.local", address: "192.168.1.51"),
            server("a-other-port", "Alpha", "alpha.local", port: 1445, address: "192.168.1.50"),
            server("i1", "192.168.1.60", "192.168.1.60"),
            server("i2", "192.168.1.61", "192.168.1.61"),
        ])
        #expect(entries.count == 5)
    }

    @Test("an unknown port counts as 445")
    func unknownPort() {
        let unresolved = server("announced", "Home NAS", "home-nas.local", port: nil)
        let hit = server("ip", "HOME-NAS", "192.168.1.20", address: "192.168.1.20")
        #expect(SMBServerList.merged([unresolved, hit]) == [unresolved])
    }

    @Test("a host name represents the machine rather than an earlier bare address")
    func prefersHostName() {
        let bare = server("ip", "192.168.1.70", "192.168.1.70", address: "192.168.1.70")
        let named = server("named", "Den PC", "den-pc.local", address: "192.168.1.70")
        #expect(SMBServerList.merged([bare, named]) == [named])
    }

    @Test("an entry that shares something with two others makes them one")
    func bridging() {
        let entries = SMBServerList.merged([
            server("a", "Alpha", "alpha.local"),
            server("b", "192.168.1.5", "192.168.1.5", address: "192.168.1.5"),
            server("c", "alpha", "192.168.1.5", address: "192.168.1.5"),
        ])
        #expect(entries.map(\.id) == ["a"])
    }

    @Test("entries are sorted by name without regard to case")
    func sorted() {
        let entries = SMBServerList.merged([
            server("1", "beta", "beta.local"), server("2", "Alpha", "alpha.local"),
        ])
        #expect(entries.map(\.name) == ["Alpha", "beta"])
    }

    // MARK: What changes it

    @Test("every change gives the whole list, and nothing new gives nothing")
    func changes() {
        var list = SMBServerList()
        #expect(list.take(.answered(scanned("192.168.1.89")))?.servers.map(\.host) == ["192.168.1.89"])
        #expect(list.take(.answered(scanned("192.168.1.89"))) == nil)
        #expect(list.take(.swept(["192.168.1.89"])) == nil)
        #expect(list.take(.answered(scanned("192.168.1.90")))?.servers.count == 2)
    }

    @Test("a finished sweep drops the hosts that did not answer it, and only those the scan found")
    func vanishedHosts() {
        var list = SMBServerList()
        let announced = server("announced", "Den PC", "den-pc.local", address: "192.168.1.70")
        _ = list.take(.announced([announced]))
        _ = list.take(.answered(scanned("192.168.1.89")))
        _ = list.take(.answered(scanned("192.168.1.90")))
        #expect(list.take(.swept(["192.168.1.90"]))?.servers.map(\.id) == ["smb-192.168.1.90", "announced"])
        #expect(list.take(.swept([]))?.servers == [announced])
    }

    @Test("an announcement replaces the one before")
    func announcements() {
        var list = SMBServerList()
        _ = list.take(.announced([server("a", "Alpha", "alpha.local")]))
        #expect(list.take(.announced([server("b", "Beta", "beta.local")]))?.servers.map(\.id) == ["b"])
        #expect(list.take(.announced([]))?.servers == [])
    }

    @Test("a hit under a host name another hit had takes its place")
    func sameHostName() {
        var list = SMBServerList()
        _ = list.take(.answered(server("smb-1", "PC", "pc.local", address: "192.168.1.1")))
        let moved = server("smb-2", "PC", "pc.local", address: "192.168.1.2")
        #expect(list.take(.answered(moved))?.servers == [moved])
    }

    @Test("a refusal to browse is told only while there is nothing to show")
    func refusal() {
        var list = SMBServerList()
        #expect(list.take(.refused("Not allowed")) == .init(servers: [], refusal: "Not allowed"))
        #expect(list.take(.answered(scanned("192.168.1.89")))?.refusal == nil)
        #expect(list.take(.swept([]))?.refusal == "Not allowed")
        #expect(list.take(.refused(nil)) == .init(servers: []))
    }
}
