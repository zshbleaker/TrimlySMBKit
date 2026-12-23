import Foundation
import Testing
@testable import TrimlySMBKit

/// A path can lead to another file by the time a lost handle is opened again.
/// Bytes of the two must never come out of one ``SMBFile``.
@Suite("Files replaced while they are open", .timeLimit(.minutes(2)))
struct SMBFileChangeTests {
    private static let size = 4 << 20

    /// `clip.mov` as version A. `how` is what makes the client open it again.
    private func open(on server: FakeServer, as name: String = "clip.mov") async throws -> (SMBClient, SMBFile) {
        #expect(try await server.send("replace \(name) \(Self.size) A 2024-05-01T10:00:00") == "ok")
        let client = server.client()
        let file = try await client.open(SMBPath(share: "share", components: [name]))
        try await expect(file, "A", in: 0..<1_000)
        _ = try await server.send("reset")
        return (client, file)
    }

    private func expect(_ file: SMBFile, _ letter: Character, in range: Range<Int64>) async throws {
        let isRight = try await file.read(range) == Data(repeating: letter.asciiValue!, count: range.count)
        #expect(isRight, "not all \(letter)")
    }

    // MARK: On the wire

    @Test("a file that is another one when it is opened again gives nothing more", .needsFakeServer, arguments: [
        "expire", "drop",
    ], [
        "\(6 << 20) B 2024-05-02T10:00:00", // another file, longer
        "\(4 << 20) B 2024-05-01T10:00:01", // the same length, written later
        "\(1 << 20) B 2024-05-01T10:00:00", // shorter
    ])
    func replaced(how: String, by version: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let (client, file) = try await open(on: server)
        let item = file.item
        _ = try await server.send("replace clip.mov \(version)")
        // What is open is still the old file.
        try await expect(file, "A", in: 1_000..<2_000)
        _ = try await server.send("reset")
        _ = try await server.send(how)

        // Several blocks, so several READs find the handle gone.
        await #expect(throws: SMBError(.fileChanged)) { try await file.read(0..<2 << 20) }
        // Both sides forget the new handle, and nothing was read through it.
        try await waitUntil { try await server.counts()["CLOSE"] == 1 }
        let counts = try await server.counts()
        #expect(counts["CREATE"] == 1)
        if how == "drop" { #expect(counts["READ"] == nil) }

        // It stays that way, and costs the server nothing.
        await #expect(throws: SMBError(.fileChanged)) { try await file.read(0..<4) }
        await #expect(throws: SMBError(.fileChanged)) { try await file.prepare() }
        await #expect(throws: SMBError(.fileChanged)) { for try await _ in file.chunks() {} }
        #expect(try await server.counts() == counts)
        #expect(file.item == item)

        let fresh = try await client.open("share/clip.mov")
        #expect(fresh.item != item)
        try await expect(fresh, "B", in: 0..<1 << 20)
    }

    @Test("a file that is still the same is read on", .needsFakeServer, arguments: ["expire", "drop"], [
        "A 2024-05-01T10:00:00", "A -", // without a date there is nothing to compare
    ])
    func unchanged(how: String, version: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let (_, file) = try await open(on: server)
        _ = try await server.send("replace clip.mov \(Self.size) \(version)")
        for _ in 0..<3 {
            _ = try await server.send(how)
            try await expect(file, "A", in: 0..<2 << 20)
        }
        #expect(try await server.counts()["CREATE"] == 3)
    }

    @Test("a read fails as a whole when the file is replaced in the middle of it", .needsFakeServer)
    func duringARead() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let (_, file) = try await open(on: server)
        _ = try await server.send("rate 10")
        let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<Int64(Self.size)) }
        try await waitUntil { try await server.counts()["READ"] ?? 0 >= 5 }
        _ = try await server.send("replace clip.mov \(Self.size) B 2024-05-02T10:00:00")
        _ = try await server.send("drop")
        #expect(await reading.value.error == SMBError(.fileChanged))
    }

    @Test("other files on the connection read on", .needsFakeServer)
    func otherFiles() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let (client, file) = try await open(on: server)
        let other = try await client.open(known: "other.mov")
        try await other.prepare()
        _ = try await server.send("reset")
        let copying = Task { try await other.expectContent(at: 0, count: 48 << 20) }
        _ = try await server.send("replace clip.mov \(Self.size) B 2024-05-02T10:00:00")
        _ = try await server.send("expire clip.mov")
        await #expect(throws: SMBError(.fileChanged)) { try await file.read(0..<2 << 20) }
        try await copying.value
        let counts = try await server.counts()
        #expect(counts["NEGOTIATE"] == nil, "the shared connection was replaced")
        #expect(counts["CREATE"] == 1)
    }

    /// The caller's item may be old. What counts is the file that its reads have
    /// come from.
    @Test("a known item only has to match from the first opening on", .needsFakeServer)
    func knownItem() async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        _ = try await server.send("replace clip.mov 3000 A 2024-05-01T10:00:00")
        let file = try await server.client().open(known: "clip.mov", size: 2_000)
        try await expect(file, "A", in: 0..<2_000)
        // A recording that goes on.
        _ = try await server.send("replace clip.mov 4000 A 2024-05-01T10:00:05")
        try await expect(file, "A", in: 0..<2_000)
        _ = try await server.send("drop")
        await #expect(throws: SMBError(.fileChanged)) { try await file.read(0..<2_000) }
        #expect(file.size == 2_000)
    }

    /// Files called late* take a second to open.
    @Test("the new handle is closed when the caller has gone meanwhile", .needsFakeServer, arguments: [
        "close", "cancel",
    ])
    func goneMeanwhile(how: String) async throws {
        let server = try await FakeServer.start()
        defer { server.stop() }
        let (client, file) = try await open(on: server, as: "late.mov")
        _ = try await server.send("replace late.mov \(Self.size) B 2024-05-02T10:00:00")
        _ = try await server.send("expire")
        let reading = Ending.of { () throws(SMBError) in _ = try await file.read(0..<1_000) }
        try await waitUntil { try await server.counts()["CREATE"] == 1 }
        if how == "close" { file.close() } else { reading.cancel() }
        #expect(await reading.value.error?.code == (how == "close" ? .closed : .cancelled))
        try await waitUntil { try await server.counts()["CLOSE"] == 1 }
        await #expect(throws: SMBError(how == "close" ? .closed : .fileChanged)) { try await file.read(0..<4) }
        try await client.open(known: "other.mov").expectContent(at: 0, count: 100)
        #expect(try await server.counts()["NEGOTIATE"] == nil)
    }

    // MARK: What counts as a change

    private func item(_ kind: SMBItem.Kind = .file, size: Int64 = 5, created: Double? = 1, written: Double? = 2) -> SMBItem {
        SMBItem(
            path: "share/a.mov", kind: kind, size: size,
            creationDate: created.map(Date.init(timeIntervalSince1970:)),
            modificationDate: written.map(Date.init(timeIntervalSince1970:))
        )
    }

    @Test("a version is the kind, the size and the date of the last change")
    func version() {
        #expect(item().isSameVersion(as: item()))
        #expect(!item().isSameVersion(as: item(size: 6)))
        #expect(!item(size: 0).isSameVersion(as: item(.directory)))
        #expect(!item().isSameVersion(as: item(written: 2.000_001)))
        #expect(item().isSameVersion(as: item(written: nil)))
        #expect(item(written: nil).isSameVersion(as: item()))
        // Some servers make it up from the other dates.
        #expect(item().isSameVersion(as: item(created: 3)))
    }

    @Test("the first opening decides, whatever comes later")
    func firstOpening() {
        let file = SMBMediaFile("share/a.mov", login: .test())
        #expect(file.isStillTheSame(as: item()))
        #expect(!file.hasChanged)
        #expect(!file.isStillTheSame(as: item(size: 6)))
        #expect(file.hasChanged)
        #expect(file.item == item())
        _ = file.isStillTheSame(as: item())
        #expect(file.hasChanged, "bytes of the other one may be what the caller expects by now")
    }
}
