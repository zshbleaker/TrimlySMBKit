import Testing
@testable import TrimlySMBKit

extension FakeServer {
    /// A client of this server, by default with a pool of its own, so that tests
    /// do not share limits.
    func client(
        host: String = "127.0.0.1",
        log: SMBLog = .disabled,
        pool: SMBConnectionPool? = nil,
        configure: (inout SMBConfiguration) -> Void = { _ in }
    ) -> SMBClient {
        var configuration = SMBConfiguration()
        configuration.connectTimeout = .seconds(20)
        configuration.requestTimeout = .seconds(20)
        configure(&configuration)
        return SMBClient(
            host: host, port: port, credentials: SMBCredentials(user: "someone", password: "secret"),
            configuration: configuration, pool: pool ?? SMBConnectionPool(log: log)
        )
    }
}

extension SMBClient {
    /// Opens a file as if it came from a listing, without asking for its
    /// attributes on a connection for metadata.
    func open(known name: String, share: String = "share", size: Int64 = 1 << 30) async throws(SMBError) -> SMBFile {
        try await open(SMBItem(path: SMBPath(share: share, components: [name]), kind: .file, size: size))
    }
}

extension SMBFile {
    /// Reads and compares with what the fake server's files hold.
    func expectContent(
        at offset: Int64, count: Int, priority: SMBPriority = .interactive,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let data = try await read(offset..<offset + Int64(count), priority: priority)
        // Not `data == …` inside the macro, which would print megabytes.
        let isRight = data == FakeServer.content(offset: offset, count: count)
        #expect(isRight, "wrong bytes at \(offset)", sourceLocation: sourceLocation)
    }
}
