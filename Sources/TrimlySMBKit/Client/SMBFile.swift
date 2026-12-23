import Foundation

/// An open file, for reading any part of it at any time.
///
/// ```swift
/// let file = try await client.open("Movies/2026/clip.mov")
/// let header = try await file.read(0..<65_536)
/// for try await chunk in file.chunks() {
///     digest.update(data: chunk)
/// }
/// ```
///
/// ## Reading
///
/// Any number of reads may run at the same time, on one file and on many. The
/// files of one share travel over one connection, which has several requests on
/// their way at once, so asking for the next range before the last one has
/// arrived is what makes reading fast. ``read(_:priority:)`` does that within one
/// range, and ``chunks(in:chunkSize:priority:)`` from one chunk to the next. A
/// caller with a queue of its own finds in ``readWindow`` how much to ask for.
///
/// ## Priorities
///
/// Reads on one connection are sent by ``SMBPriority``, and within one priority
/// they take turns, 256 KiB each. So the priority should say what happens when
/// the bytes come late. See ``SMBPriority`` for how to choose.
///
/// ## Errors
///
/// A failure of one file, such as a damaged sector, ends only the read that ran
/// into it. When a connection is lost, reads are repeated on a new one without
/// the caller noticing, but the same part of a read only once. A read either
/// returns everything it was asked for or throws.
///
/// ## A file that changes
///
/// The server may forget an open file, when it restarts or the connection is
/// lost. The library then opens the path again, and the file that is there now
/// has to be the one it opened first: a file, with the same size and, where the
/// server gives one, the same modification date. Otherwise all reads, from then
/// on and for good, throw ``SMBError/Code/fileChanged``, and no byte of the other
/// file is returned. To go on, open the path again with ``SMBClient``.
///
/// So a file that is still being written can be read, but only until it has to be
/// opened again. Writing to a file while it stays open is not noticed.
///
/// ## Closing
///
/// ``close()`` closes the file on the server, and so does releasing it. The file
/// keeps its client alive, so the client need not be kept for it.
public final class SMBFile: Sendable {
    /// The file's name, size and dates when it was first opened. For a file that
    /// was opened as an ``SMBItem``, this is that item.
    public let item: SMBItem
    let client: SMBClient
    private let media: SMBMediaFile

    /// Takes over `media`, which is closed with this.
    init(_ item: SMBItem, _ media: SMBMediaFile, client: SMBClient) {
        self.item = item
        self.media = media
        self.client = client
    }

    deinit { close() }

    /// Where the file is.
    public var path: SMBPath { media.path }
    /// The size of ``item``. Reads end there, even if the file has grown since.
    public var size: Int64 { item.size }

    // MARK: Reading

    /// Reads a range, all of it.
    ///
    /// Only the part of `range` that lies inside the file is read. If there is
    /// none, the result is empty and the server is not asked.
    ///
    /// The bytes are received straight into the memory of the result, which is
    /// taken up in full from the start. Read very large ranges with
    /// ``chunks(in:chunkSize:priority:)``.
    ///
    /// When the task is cancelled, this throws ``SMBError/Code/cancelled`` at
    /// once. Requests the server already has are finished in the background.
    ///
    /// - Throws: ``SMBError/Code/truncated`` when the file has become shorter
    ///   than ``size``, ``SMBError/Code/fileChanged`` when the path leads to
    ///   another version of the file by now, and ``SMBError/Code/closed`` after
    ///   ``close()``.
    public func read(
        _ range: Range<Int64>, priority: SMBPriority = .interactive
    ) async throws(SMBError) -> Data {
        guard !media.isClosed else { throw SMBError(.closed) }
        guard !Task.isCancelled else { throw SMBError(.cancelled) }
        let range = range.clamped(to: 0..<size)
        guard !range.isEmpty else { return Data() }
        return try await start(range, priority).data
    }

    /// Connects and opens the file on the server, unless that has been done.
    ///
    /// The first read does this by itself. Preparing the file earlier takes the
    /// time for it, up to several seconds, out of that read.
    public func prepare(priority: SMBPriority = .interactive) async throws(SMBError) {
        guard !media.isClosed else { throw SMBError(.closed) }
        guard !Task.isCancelled else { throw SMBError(.cancelled) }
        _ = try await start(0..<0, priority).data
    }

    /// How many bytes are worth having on their way at the moment, from 256 KiB
    /// to 8 MiB.
    ///
    /// It covers what the connection can carry during a round trip, and so follows
    /// the speed and distance of the server. For callers that schedule their own
    /// reads: fewer bytes leave the connection idle, while more only wait in line,
    /// where they are harder to take back. It belongs to the connection, so all
    /// files that are read at the same time share it.
    ///
    /// The value is that of the latest answer to this file, and 256 KiB before
    /// there is one.
    public var readWindow: Int { media.readWindow }

    /// Begins to read a range inside the file.
    func start(_ range: Range<Int64>, _ priority: SMBPriority) throws(SMBError) -> SMBRead {
        guard !media.hasChanged else { throw SMBError(.fileChanged) }
        let read = try SMBRead(range, of: media, priority: priority)
        client.pool.start(read)
        return read
    }

    // MARK: Reading in order

    /// The file, or a part of it, as a sequence of chunks in order.
    ///
    /// About ``readWindow`` bytes are requested ahead of the chunk being used, and
    /// at least two requests, so the connection stays busy. No more than that is
    /// held in memory, however slowly the chunks are used. Leaving the loop, or
    /// cancelling its task, cancels what has been requested ahead.
    ///
    /// Chunks below 64 KiB are requested together, about 64 KiB at a time, and
    /// copied out of that. So small chunks cost the server no more than large
    /// ones, and an error can come up to that much before the place it is about.
    ///
    /// Nothing is read before the first chunk is asked for, and each loop over the
    /// sequence reads anew.
    ///
    /// - Parameters:
    ///   - range: What to read, `nil` for the whole file. Only the part that lies
    ///     inside the file is read.
    ///   - chunkSize: The size of every chunk but the last, at least 1.
    ///   - priority: For all reads. One that nobody waits for right now, such as a
    ///     copy in the background, is well served by ``SMBPriority/background``.
    public func chunks(
        in range: Range<Int64>? = nil, chunkSize: Int = 1 << 20, priority: SMBPriority = .interactive
    ) -> Chunks {
        precondition(chunkSize > 0, "A chunk needs at least one byte.")
        return Chunks(
            file: self, range: (range ?? 0..<size).clamped(to: 0..<size), chunkSize: chunkSize, priority: priority
        )
    }

    /// See ``SMBFile/chunks(in:chunkSize:priority:)``.
    public struct Chunks: AsyncSequence, Sendable {
        public typealias Element = Data
        public typealias Failure = SMBError

        let file: SMBFile
        let range: Range<Int64>
        let chunkSize: Int
        let priority: SMBPriority

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(readAhead: SMBReadAhead(self)) }

        public struct AsyncIterator: AsyncIteratorProtocol {
            let readAhead: SMBReadAhead

            public mutating func next() async throws(SMBError) -> Data? {
                try await readAhead.chunk()
            }

            public mutating func next(
                isolation actor: isolated (any Actor)?
            ) async throws(SMBError) -> Data? {
                try await readAhead.chunk()
            }
        }
    }

    // MARK: Closing

    /// Closes the file for good. Reads that are running, and all later ones,
    /// throw ``SMBError/Code/closed``. Returns at once.
    public func close() { client.pool.close(media) }
}
