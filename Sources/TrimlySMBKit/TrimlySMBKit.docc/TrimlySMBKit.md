# ``TrimlySMBKit``

A read-only SMB client for streaming media.

## Overview

TrimlySMBKit is built on libsmb2 and meant for playing and analyzing media that
stays on a server: reads carry a priority, many of them travel at the same time,
and one bad file does not stall the others. It never writes, renames or deletes.

```swift
let client = SMBClient(host: "nas.local", credentials: SMBCredentials(user: "me", password: password))
let file = try await client.open("Movies/2026/clip.mov")
let header = try await file.read(0..<65_536, priority: .playback)
for try await chunk in file.chunks(priority: .background) {
    analyze(chunk)
}
```

Connecting, signing in, retrying, and deciding how much to have on its way are up
to the library. The caller says what it needs and how urgent it is.

## Topics

### Essentials

- <doc:GettingStarted>

### Reading media

- <doc:ReadingMedia>
- <doc:SchedulingReads>
- <doc:PlayingWithAVFoundation>
- ``SMBFile``
- ``SMBFile/Chunks``
- ``SMBFile/Chunks/AsyncIterator``
- ``SMBPriority``

### Talking to a server

- ``SMBClient``
- ``SMBCredentials``
- ``SMBConfiguration``
- ``SMBConfiguration/Encryption-swift.enum``

### Connections and time limits

- <doc:Connections>
- ``SMBConnectionPool``

### Naming things on a server

- ``SMBPath``
- ``SMBItem``
- ``SMBItem/Kind-swift.enum``
- ``SMBShare``

### Finding servers

- <doc:FindingServers>
- ``SMBServerBrowser``
- ``SMBServerBrowser/Found``
- ``SMBServerBrowser/Results-swift.struct``
- ``SMBServerBrowser/Results-swift.struct/Iterator``
- ``SMBServer``

### Errors and logging

- ``SMBError``
- ``SMBError/Code-swift.enum``
- ``SMBLog``
- ``SMBLog/Level``
