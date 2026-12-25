# Reading media

Read fast, say what is urgent, and drop what is no longer needed.

## Overview

A request to a server takes a round trip however little it asks for. A
connection is fast when several requests are on their way at once. The library
does that in three ways:

- One ``SMBFile/read(_:priority:)`` of a large range is cut into blocks of
  256 KiB that travel together. On a very slow link the blocks are smaller.
- ``SMBFile/chunks(in:chunkSize:priority:)`` asks for the next chunks while you
  use the last one.
- Reads you start at the same time, on one file or many, share the connection.

Reading a file in small pieces, each awaited before the next is asked for, is
the slow way.

## How much should be on its way

``SMBFile/readWindow`` is what the connection can use at the moment, from
256 KiB to 8 MiB. It follows the round trip and the rate. ``SMBFile/chunks(in:chunkSize:priority:)``
keeps about that much ahead by itself. If you schedule your own reads, keep
about that many bytes out: fewer leave the link idle, more only wait in line.
<doc:SchedulingReads> shows a scheduler with a cache of its own.

## Priorities

Each read has an ``SMBPriority``. Choose by what happens when the bytes come
late.

| Priority | Use it for |
| --- | --- |
| ``SMBPriority/playback`` | What a player needs very soon, or the picture stops |
| ``SMBPriority/interactive`` | Someone waits: a thumbnail, a file's header, an export. The default |
| ``SMBPriority/batch`` | Someone waits for one of many: a picture for each file of a folder, a check of each file that was added |
| ``SMBPriority/readAhead`` | A player's buffer further ahead |
| ``SMBPriority/background`` | Read-ahead for work that can wait, such as an analysis |

Do not ask for a whole file as ``SMBPriority/playback``. It gains nothing and
holds up everyone else. While playback reads wait, interactive and batch reads
together still get about a quarter of the connection. While interactive reads
wait, batch reads together get about a quarter of what those get, however many
there are. A read that has waited for 3 seconds goes first, whatever its
priority.

Priorities order the reads on one connection. Files of one client on one share
use one connection; other shares and other clients use their own.

## Chunks

```swift
for try await chunk in file.chunks(in: start..<file.size, chunkSize: 1 << 20, priority: .background) {
    handle(chunk)
}
```

The chunks come in order and have the given size, but for the last one. A slow
loop does not fill the memory: only about the read window, and at least two
requests, is read ahead. Chunks below 64 KiB are requested together, so a small
size costs no round trips. Leaving the loop or cancelling its task cancels what was
asked for.

## Cancellation

Cancelling the task of a read makes it throw ``SMBError/Code/cancelled`` at
once. Parts that have not been sent are not sent. Requests the server already
has are finished in the background and their bytes are thrown away, so the
connection stays usable.

## How a jump should look

When a player jumps, the reads for the old position are worth nothing. Cancel
them, and start at the new position at once. Keep the file open; reopening it
costs more than it saves.

```swift
actor ReadAhead {
    private let file: SMBFile
    private var task: Task<Void, any Error>?

    init(_ file: SMBFile) {
        self.file = file
    }

    /// Returns what is needed now and reads on behind it.
    func jump(to position: Int64, store: @escaping @Sendable (Data) -> Void) async throws -> Data {
        task?.cancel()
        let first = position..<position + 1 << 20
        let data = try await file.read(first, priority: .playback)
        task = Task { [file] in
            for try await chunk in file.chunks(in: first.upperBound..<file.size, priority: .readAhead) {
                store(chunk)
            }
        }
        return data
    }
}
```

The library keeps no cache, and it does not join reads that overlap. What you
read once, keep if you need it again, and do not ask for the same range twice.
A real player also stops reading ahead when its buffer is full, which this
example does not.

## A file that changes

``SMBFile/size`` is fixed when the file is opened. A file that grows is read up
to that size. One that has become shorter makes a read beyond its end throw
``SMBError/Code/truncated``.

All bytes that one ``SMBFile`` returns come from one version of the file. When a
connection is lost, the library opens the path again and compares the size and
the modification date with those of the first time. If they differ, this and every
later read of the file throws ``SMBError/Code/fileChanged``, while other files on
the connection go on. Throw away what you have kept of the file, and open its path
again:

```swift
do throws(SMBError) {
    return try await file.read(range)
} catch {
    guard error.code == .fileChanged else { throw error }
    cache.removeAll()
    file = try await client.open(file.path)
    return try await file.read(range)
}
```

This also happens to a file that is still being recorded and has grown when its
connection is lost. A file replaced by one of the same size and date, or written
to while it stays open, is not noticed.

## Opening ahead of time

``SMBClient/open(_:priority:)-(SMBPath,SMBPriority)`` returns when the server has
opened the file. That takes one round trip, after connecting if need be.

``SMBClient/open(_:priority:)-(SMBItem,_)`` returns at once and leaves both to the
first read. ``SMBFile/prepare(priority:)`` does them earlier, and
``SMBConfiguration/opensFilesEagerly`` makes that `open` wait for them; it is on
by default on tvOS.
