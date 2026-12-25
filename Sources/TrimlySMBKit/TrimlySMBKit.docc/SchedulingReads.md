# Scheduling reads yourself

Bring your own cache, read-ahead and priorities, and leave the connection to the library.

## Overview

``SMBFile/chunks(in:chunkSize:priority:)`` reads ahead for you, in one direction.
A program that keeps what it has read, serves requests that come in any order or
decides itself what is urgent asks with ``SMBFile/read(_:priority:)`` instead,
and runs its own queue. The library still cuts, sends, orders and retries the
requests; it keeps no cache and reads nothing that was not asked for.

The scheduler below, with a program around it, is in
`Snippets/ScheduleReads.swift`:

```sh
SMB_HOST=nas.local SMB_USER=me SMB_PASSWORD=... swift run ScheduleReads "Movies/clip.mp4"
```

## The scheduler

```swift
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
```

## What to ask for

Ask in blocks of 256 KiB. That is the most that one request to a server carries,
and a read hands over nothing until all of its range has arrived, so small blocks
can be used as they come and little is wasted when the reader jumps. Smaller
ones cost the server a request each, and a connection has at most 32 on their way.

## How many to keep out

Keep about ``SMBFile/readWindow`` bytes out, and one block more. Fewer leave the
link idle for a round trip between one answer and the next request. The value
follows the link, from 256 KiB to 8 MiB, so ask for it each time rather than
once. Until the first answer it is 256 KiB, which is two blocks.

More than that is not sent yet. It gains nothing, and it has costs:

- The memory for the whole result of a read is taken when the read starts.
- The priority of a read is fixed when it starts.
- A request that has waited for 3 seconds goes first. A long queue of read-ahead
  turns into one that goes ahead of what you need now.

The window belongs to the connection, which the files of one client on one share
have in common. With several files read at once, each may keep that much out,
and the priorities decide whose request goes next. Count the memory.

## Priorities

What somebody waits for now is ``SMBPriority/playback`` or
``SMBPriority/interactive``, and what is read in advance is
``SMBPriority/readAhead`` or ``SMBPriority/background``. ``SMBPriority`` says how
to choose.

A block that is needed while it is on its way as read-ahead is waited for. It is
one of the oldest of its priority, so it waits only behind what is more urgent.
Cancelling it to ask again as urgent would fetch its bytes twice if the server
already has the request, because the library does not join reads.

## What a cancelled read does

Cancel the task that reads. ``SMBFile/read(_:priority:)`` then throws
``SMBError/Code/cancelled`` at once, and:

- Requests that have not been sent are not sent.
- Requests that the server has are finished in the background and their bytes
  thrown away. Until then they take their part of the window, so the reads for a
  new place wait for room. The window is kept to about a second of what the link
  carries for this reason.
- The connection and the file stay usable.

A read whose bytes had all arrived when its task was cancelled returns them. So
decide by your own state what to do with a result, not by having cancelled it.

## When chunks is the better choice

For a pass through a file or a range from start to end, such as a copy, a
checksum, an export or an analysis, use
``SMBFile/chunks(in:chunkSize:priority:)``. It keeps the window filled, holds no
more than that in memory however slowly you go, takes chunks of any size, and
cancels what it asked for when you leave the loop.

## Read ahead in one place only

A program with a read-ahead of its own should read its blocks with
``SMBFile/read(_:priority:)``, which asks for the range and nothing beyond it.
Filling its cache from ``SMBFile/chunks(in:chunkSize:priority:)`` instead puts a
second read-ahead underneath: the chunks ask for about a window beyond what has
been taken from them, hold that memory outside your limit, and ask for all of it
at the one priority they were given. Dropping what yours no longer needs does not stop
it; only leaving the loop does.

## What the example leaves out

It serves one reader at a time: a jump cancels what another caller waits for, and
cancelling a caller does not cancel its read. It keeps at most 80 blocks, 20 MiB,
for one file, where a program with several files wants one limit for all of
them. After ``SMBError/Code/fileChanged`` it has to be
thrown away, cache and all, and the path opened again, see <doc:ReadingMedia>.
