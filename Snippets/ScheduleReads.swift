// Reads a file on an SMB server in blocks that the program schedules itself,
// with a cache, a read-ahead and priorities of its own. It reads some blocks in
// the middle, then all of the file from the start, and prints its SHA-256.
//
//   SMB_HOST=nas.local SMB_USER=me SMB_PASSWORD=... \
//       swift run ScheduleReads "Movies/clip.mp4"

import CryptoKit
import Foundation
import TrimlySMBKit

/// Reads a file in blocks for one reader, and reads on ahead of it.
actor BlockReader {
    /// The most that one request carries.
    static let blockSize: Int64 = 256 << 10
    /// How many blocks to have ahead of the reader, and to keep behind it.
    private static let ahead: Int64 = 64, behind: Int64 = 16

    private let file: SMBFile
    /// The library keeps no cache, so this does.
    private var cache: [Int64: Data] = [:]
    /// The blocks that have been asked for and have not arrived. One that failed
    /// stays, so that reading ahead does not ask for it again and again.
    private var reads: [Int64: Task<Data, any Error>] = [:]
    /// The block that was asked for last.
    private var position: Int64 = 0

    init(_ file: SMBFile) {
        self.file = file
    }

    deinit {
        for read in reads.values { read.cancel() }
    }

    /// Block number `index` of the file. A call for a block far from the last
    /// one cancels what is on its way for the old place.
    func block(_ index: Int64) async throws -> Data {
        position = index
        for (other, read) in reads where other < index || other >= index + Self.ahead {
            read.cancel()
            reads[other] = nil
        }
        if let data = cache[index] {
            readAhead()
            return data
        }
        // A block that is on its way already is waited for. Its priority cannot
        // be raised, and asking again could fetch its bytes twice.
        let read = reads[index] ?? start(index, .playback)
        readAhead()
        do {
            return try await read.value
        } catch {
            // Whoever asked has been told. The next time it is read anew.
            if reads[index] == read { reads[index] = nil }
            throw error
        }
    }

    /// Keeps about ``SMBFile/readWindow`` on its way, and one block more, so
    /// that the link does not idle between an answer and the next request.
    private func readAhead() {
        let wanted = file.readWindow / Int(Self.blockSize) + 1
        var next = position + 1
        while reads.count < wanted, next < position + Self.ahead, next * Self.blockSize < file.size {
            if cache[next] == nil, reads[next] == nil { start(next, .readAhead) }
            next += 1
        }
    }

    @discardableResult
    private func start(_ index: Int64, _ priority: SMBPriority) -> Task<Data, any Error> {
        // The library ends the range where the file ends.
        let range = index * Self.blockSize..<(index + 1) * Self.blockSize
        let read = Task { [file, weak self] in
            let data = try await file.read(range, priority: priority)
            await self?.keep(data, as: index)
            return data
        }
        reads[index] = read
        return read
    }

    private func keep(_ data: Data, as index: Int64) {
        // A cancelled read brings its bytes all the same if they were there
        // already. They are the right ones for this block, so they are kept.
        reads[index] = nil
        cache[index] = data
        cache = cache.filter { $0.key >= position - Self.behind && $0.key < position + Self.ahead }
        readAhead()
    }
}

let environment = ProcessInfo.processInfo.environment
guard CommandLine.arguments.count == 2, let host = environment["SMB_HOST"] else {
    print("Set SMB_HOST, SMB_USER and SMB_PASSWORD, and name a file as share/folder/name.")
    exit(2)
}
let client = SMBClient(
    host: host,
    port: environment["SMB_PORT"].flatMap { UInt16($0) } ?? 445,
    credentials: SMBCredentials(user: environment["SMB_USER"] ?? "guest", password: environment["SMB_PASSWORD"] ?? "")
)
let file = try await client.open(SMBPath(CommandLine.arguments[1]), priority: .playback)
let reader = BlockReader(file)
let count = (file.size + BlockReader.blockSize - 1) / BlockReader.blockSize

// As a player does: a few blocks from the middle, then a jump.
for index in count / 2..<min(count / 2 + 8, count) {
    _ = try await reader.block(index)
}
var digest = SHA256()
for index in 0..<count {
    digest.update(data: try await reader.block(index))
}
let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
print("blocks=\(count) sha256=\(hash)")
