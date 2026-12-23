import Foundation
import Testing
@testable import TrimlySMBKit

/// What listings and queries return. The names, sizes and times are `TREE` and
/// `SHARES` in `Tools/fake-smb-server.py`.
@Suite("Folders, attributes and shares", .timeLimit(.minutes(2)), .needsFakeServer)
struct SMBListingTests {
    private struct Expected {
        let name: String
        var kind = SMBItem.Kind.file
        var size: Int64 = 0
        let modified: TimeInterval
    }

    /// The server's `folder`, in its order.
    private static let folder = [
        Expected(name: "clip 10.mov", size: 1_010, modified: 1_710_065_410.101010),
        Expected(name: "Sub B", kind: .directory, modified: 1_709_337_602),
        Expected(name: "🎬 take.mov", size: 303, modified: 1_709_434_983.030303),
        Expected(name: "link.mov", kind: .symbolicLink, size: 8, modified: 1_709_525_044.040404),
        Expected(name: "zero.mov", size: 0, modified: 946_684_799.999999),
        Expected(name: "clip 9.mov", size: (5 << 30) + 9, modified: 1_709_975_349.090909),
        Expected(name: "sub a", kind: .directory, modified: 1_709_251_201),
        Expected(name: "Caf\u{e9}.mov", size: 505, modified: 1_709_615_105.050505),
        Expected(name: "Cafe\u{301} 2.mov", size: 606, modified: 1_709_705_166.060606),
    ]

    /// `==` on strings calls the two spellings of é the same. The server does not.
    private func scalars(_ text: String) -> [Unicode.Scalar] { Array(text.unicodeScalars) }

    private func expect(_ item: SMBItem, is expected: Expected, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(scalars(item.name) == scalars(expected.name), sourceLocation: sourceLocation)
        #expect(item.kind == expected.kind, "\(expected.name)", sourceLocation: sourceLocation)
        #expect(item.size == expected.size, "\(expected.name)", sourceLocation: sourceLocation)
        // To the microsecond, all a `Date` of this century holds. The server
        // creates everything a day and half a second before its last change.
        let modified = item.modificationDate?.timeIntervalSince1970 ?? 0
        #expect(abs(modified - expected.modified) < 0.000_001, "\(expected.name)", sourceLocation: sourceLocation)
        let created = item.creationDate?.timeIntervalSince1970 ?? 0
        #expect(abs(created - (expected.modified - 86_400.5)) < 0.000_001, "\(expected.name)", sourceLocation: sourceLocation)
    }

    @Test("a folder lists its entries in the server's order")
    func folder() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let items = try await server.client().items(in: "share/folder")
        try #require(items.count == Self.folder.count)
        for (item, expected) in zip(items, Self.folder) {
            expect(item, is: expected)
            #expect(item.path.share == "share")
            #expect(item.path.components.map(scalars) == ["folder", expected.name].map(scalars))
        }
    }

    @Test("a share lists its top folder")
    func share() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let items = try await server.client().items(in: "share")
        #expect(items.map(\.path) == ["share/root.mov", "share/large", "share/folder", "share/empty"])
        #expect(items.map(\.kind) == [.file, .directory, .directory, .directory])
    }

    @Test("a folder of several replies is complete, without duplicates")
    func largeFolder() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let items = try await server.client().items(in: "share/large").sorted { $0.name < $1.name }
        #expect(items.map(\.name) == (0..<2_000).map { String(format: "clip %04d.mov", $0) })
        #expect(items.map(\.size) == (0..<2_000).map { Int64($0) })
        #expect(try await server.counts()["QUERY_DIRECTORY"] ?? 0 > 2)
    }

    @Test("an empty folder lists nothing")
    func emptyFolder() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        #expect(try await server.client().items(in: "share/empty").isEmpty)
    }

    @Test("asking for one item gives what its folder lists, links included")
    func items() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        for expected in Self.folder {
            let path = try SMBPath(share: "share", components: ["folder", expected.name])
            let item = try await client.item(at: path)
            expect(item, is: expected)
            #expect(item.path == path)
        }
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    @Test("a share is described by its top folder, and only if it exists")
    func shareItem() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        expect(
            try await client.item(at: "share"),
            is: Expected(name: "share", kind: .directory, modified: 1_704_067_200)
        )
        let error = await #expect(throws: SMBError.self) { try await client.item(at: "missing") }
        #expect(error?.code == .shareUnavailable)
    }

    @Test("dates before 1970 are right, and missing ones are left out")
    func dates() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let old = try await client.item(at: "share/old.mov")
        expect(old, is: Expected(name: "old.mov", size: 707, modified: -173_059_199.292929))
        let undated = try await client.item(at: "share/clip.mov")
        #expect(undated.modificationDate == nil)
        #expect(undated.creationDate == nil)
    }

    @Test("the share list holds disk shares with their comments")
    func shares() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let shares = try await client.shares()
        #expect(shares == [
            SMBShare(name: "Movies 10", comment: "Films"), SMBShare(name: "Pr\u{f6}jekte", comment: "Gr\u{f6}\u{df}er"),
            SMBShare(name: "Movies 9"), SMBShare(name: "archive"),
        ])
        #expect(try await client.items(in: SMBPath(share: shares[1].name)).count == 4)
    }

    /// One request's refusal is an answer: nobody reconnects over it.
    @Test("a folder that cannot be listed keeps the connection", arguments: [
        ("missing", SMBError(.notFound, status: 0xC000_0034, posixCode: ENOENT)),
        ("root.mov", SMBError(.failed, status: 0xC000_0103, posixCode: ENOTDIR)),
        ("bad", SMBError(.failed, status: 0xC000_0185, posixCode: EIO)),
    ])
    func refusedFolder(name: String, error: SMBError) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        await #expect(throws: error) { try await client.items(in: SMBPath("share/\(name)")) }
        #expect(try await client.items(in: "share/empty").isEmpty)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    @Test("a missing file keeps the connection")
    func missingFile() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        // The query is three requests in one message. The later two fail as well,
        // for a reason of their own that explains nothing.
        await #expect(throws: SMBError(.notFound, status: 0xC000_0034, posixCode: ENOENT)) {
            try await client.item(at: "share/missing.mov")
        }
        #expect(try await client.item(at: "share/root.mov").size == 4_096)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// A server whose lengths do not add up must not make us read past its reply.
    @Test("attributes with a name longer than the reply keep the rest")
    func brokenAttributes() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        #expect(try await client.item(at: "share/brokenname.mov").size == 12 << 30)
        #expect(try await client.items(in: "share/folder").count == Self.folder.count)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }

    /// Nor lose or repeat entries, or walk the reply forever.
    @Test("a listing that does not decode fails", arguments: ["brokenentry", "brokenoffset"])
    func brokenListing(name: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let client = server.client()
        let error = await #expect(throws: SMBError.self) { try await client.items(in: SMBPath("share/\(name)")) }
        #expect(error?.code == .failed)
        #expect(error?.posixCode == EIO)
        #expect(try await client.items(in: "share/folder").count == Self.folder.count)
        #expect(try await server.counts()["NEGOTIATE"] == 1)
    }
}
