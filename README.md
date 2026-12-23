# TrimlySMBKit

A read-only SMB client library in Swift for media that stays on a server: for
players, editors and analysis tools on iOS, macOS, tvOS and visionOS. It is
built on [libsmb2](#libsmb2). Reads carry a priority, many of them travel at the
same time, and one bad file does not stop the others.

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
`AVPlayer`.

## What it does for you

- **Connections.** Opened when needed, kept, and replaced when they die. Files
  are read on connections of their own, so a folder that hangs does not stop a
  playing file.
- **Pipelining.** Several requests are on their way at once, as many bytes as the
  round trip and the speed of the link call for.
- **Priorities.** What a player is waiting for goes before thumbnails and
  analysis, without stopping them.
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

- iOS 26, macOS 26, tvOS 26 or visionOS 26.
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
    platforms: [.macOS(.v26)],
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

### The dynamic libsmb2

libsmb2 is built as a dynamic library of its own, and what you ship has to
contain it:

- Xcode embeds `libsmb2.framework` in an app whose target depends on the
  package. If only a framework of yours links the package, check that the app
  embeds it.
- `swift build` puts `liblibsmb2.dylib` beside the executable. Keep the two
  together when you copy a tool elsewhere.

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
[7.0.0-trimly.1 of zshbleaker/libsmb2](https://github.com/zshbleaker/libsmb2/tree/7.0.0-trimly.1),
which adds a Swift package manifest and a few changes to connecting and to
opening files. The licence text is in that repository. It is a separate dynamic
library so that whoever has your app can replace it, as the LGPL asks; read the
licence for what else it asks of you.

## License

TrimlySMBKit is under the MIT licence, see [LICENSE](LICENSE). That covers its
own code only: libsmb2 keeps its own licence, the LGPL, version 2.1 or later.
