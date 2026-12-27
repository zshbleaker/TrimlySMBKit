# TrimlySMBKit

A read-only SMB client library in Swift that gets all it can out of a limited
link. It is for media that stays on a server: players, editors and analysis
tools on iOS, macOS, tvOS and visionOS, often on Wi-Fi or further from the
server than that. It keeps the link full, sends what is urgent first, and one
bad file does not stop the others. It is built on [libsmb2](#libsmb2).

## Using the whole link

A client that asks for one piece, waits for it and then asks for the next leaves
the link idle for a round trip every time. TrimlySMBKit does not wait:

- **Many requests at once.** A large read is cut into blocks of 256 KiB that
  travel together, and reads of several files on one share go over the same
  connection.
- **A window that sizes itself.** How many bytes are on their way follows the
  round trip and the rate measured on the connection, from 256 KiB to 8 MiB.
  Too few would leave the link idle; too many would make an urgent read wait in
  a long queue, so it stays within about a second of what the link carries.
- **Read-ahead.** `SMBFile.chunks` asks for the next chunks while you use the
  last one. A caller that schedules its own reads can ask `SMBFile.readWindow`
  how much to keep out, see
  [Scheduling reads yourself](Sources/TrimlySMBKit/TrimlySMBKit.docc/SchedulingReads.md).
- **Priorities.** A full link has to be shared. What a player is waiting for
  goes first, thumbnails and analysis still get through, and a read that has
  waited for 3 seconds goes next whatever its priority.

Reading one file from start to end, against the fake server of the tests with
its rate capped and a round trip added:

| Link rate | Added round trip | Throughput |
| --- | --- | --- |
| 110 MB/s | 2 ms | 109 MB/s |
| 20 MB/s | 10 ms | 20.0 MB/s |
| 5 MB/s | 30 ms | 5.0 MB/s |

That is loopback with no packet loss, so it says how the library uses a link and
not how fast your server or your Wi-Fi is. `Tools/bench.sh` runs it again;
[Measuring](#measuring) is about real servers.

## Quick start

A command-line program, `main.swift`, with the server, user and file replaced by
yours:

```swift
import Foundation
import TrimlySMBKit

let client = SMBClient(
    host: "nas.local",
    credentials: SMBCredentials(user: "me", password: ProcessInfo.processInfo.environment["SMB_PASSWORD"] ?? "")
)

for share in try await client.shares() {
    print(share.name)
}
for item in try await client.items(in: "Movies") {
    print(item.name, item.size)
}

let file = try await client.open("Movies/clip.mov")
let header = try await file.read(0..<65_536, priority: .playback)
print("read \(header.count) of \(file.size) bytes")

var received = 0
for try await chunk in file.chunks() {
    received += chunk.count
}
print("read \(received) bytes")
client.close()
```

The DocC documentation in `Sources/TrimlySMBKit/TrimlySMBKit.docc` goes on from
here: reading fast, playing with `AVPlayer`, connections and time limits, and
finding servers. `Snippets/PlayWithAVPlayer.swift` plays a file with
`AVPlayer`, and `Snippets/ScheduleReads.swift` reads one with a cache and a
read-ahead of its own.

## What it does for you

- **Connections.** Opened when needed, kept, and replaced when they die. Files
  are read on connections of their own, so a folder that hangs does not stop a
  playing file.
- **Retries.** A read goes on over a new connection after the old one is lost.
- **Isolation.** A damaged or locked file ends the read that ran into it, and
  nothing else.
- **Finding servers.** Those that Bonjour announces, and those that announce
  nothing.
- **Encryption**, when the server demands it, or always if you ask.

## What it does not do

- It only reads. There is no writing, renaming or deleting.
- It signs in with NTLM, including as a guest. There is no Kerberos.
- No DFS.
- Symbolic links are reported and never followed.
- No SMB 1.
- It keeps no cache. Every read asks the server.

## Requirements

- iOS 18, macOS 15, tvOS 18 or visionOS 2, or later.
- A Swift 6.2 toolchain or later.
- In the app's `Info.plist`, `NSLocalNetworkUsageDescription` to reach a server
  on the local network, and `_smb._tcp` under `NSBonjourServices` to find
  servers with `SMBServerBrowser`:

  ```xml
  <key>NSLocalNetworkUsageDescription</key>
  <string>Plays files from servers on your network.</string>
  <key>NSBonjourServices</key>
  <array>
      <string>_smb._tcp</string>
  </array>
  ```

- A sandboxed macOS app needs the entitlement
  `com.apple.security.network.client`.

The package brings its own privacy manifest.

## Installation

With SwiftPM, in `Package.swift`:

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MyTool",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/zshbleaker/TrimlySMBKit", from: "1.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "MyTool",
            dependencies: [.product(name: "TrimlySMBKit", package: "TrimlySMBKit")]
        ),
    ]
)
```

In Xcode: File > Add Package Dependencies, enter
`https://github.com/zshbleaker/TrimlySMBKit`, keep the rule Up to Next Major
Version from 1.0.0, and add the `TrimlySMBKit` product to your target.

### A dynamic library

TrimlySMBKit is built as a dynamic library, with libsmb2 inside it, and what you
ship has to contain it:

- Xcode embeds `TrimlySMBKit.framework` in an app whose target depends on the
  package. If only a framework of yours links the package, check that the app
  embeds it.
- `swift build` puts `libTrimlySMBKit.dylib` beside the executable. Keep them
  together when you copy a tool elsewhere.

Do not link another copy of libsmb2 into the same app.

## Measuring

`smbprobe` talks to a server from a Mac. The password is read from
`SMB_PASSWORD` or asked for, never taken as an argument.

```sh
swift run -c release smbprobe --help
swift run -c release smbprobe shares --host nas.local --user me
swift run -c release smbprobe ls Movies --host nas.local --user me
swift run -c release smbprobe discover
```

`bench` measures how a server serves a file. To see what a change does, keep the
result of the old build and compare:

```sh
swift run -c release smbprobe bench Movies/clip.mov --host nas.local --user me --json > before.json
swift run -c release smbprobe bench Movies/clip.mov --host nas.local --user me --compare before.json
```

What a Mac measures says little about a phone or a television on Wi-Fi.
[`Examples/ProbeApp`](Examples/ProbeApp/README.md) runs the same measurements on
a device:

```sh
DEVELOPMENT_TEAM=ABCDE12345 SMB_HOST=nas.local SMB_USER=me \
    Tools/bench-device.sh --device "Living Room" "Movies/clip.mov"
```

## Building and testing

```sh
swift build
Tools/test.sh
```

The tests run on macOS, against a fake server on loopback that needs `python3`
(3.8 or later). [CONTRIBUTING.md](CONTRIBUTING.md) has the rest.

## libsmb2

TrimlySMBKit uses [libsmb2](https://github.com/sahlberg/libsmb2), which is
licensed under the LGPL, version 2.1 or later. It builds one exact version of a
fork, the tag
[7.0.0-trimly.3 of zshbleaker/libsmb2](https://github.com/zshbleaker/libsmb2/tree/7.0.0-trimly.3),
which adds a Swift package manifest and a few changes to connecting and to
opening files. The licence text is in that repository.

libsmb2 is linked into the TrimlySMBKit library. The LGPL asks that whoever has
your app can use it with a changed libsmb2. They can: put the changed one into
`Package.swift`, build TrimlySMBKit and replace the library in the app. So ship
TrimlySMBKit as the dynamic library it is, and if you change it, make your
sources available too. Read the licence for what else it asks of you.

## Used in Trimly

[Trimly](https://apps.apple.com/app/id6773276396) uses this library throughout,
and the library continues to change with that app.

## License

TrimlySMBKit is under the MIT licence, see [LICENSE](LICENSE). That covers its
own code only: libsmb2 keeps its own licence, the LGPL, version 2.1 or later.
