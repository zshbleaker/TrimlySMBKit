# Getting started

Sign in, look around, open a file and read it.

## Overview

The package's README says how to add the library and what an app has to declare
in its `Info.plist`.

## Make a client

An ``SMBClient`` is one login to one server. Making it does not connect and does
not fail. The first request connects, and a wrong password or address is found
out there.

```swift
let client = SMBClient(
    host: "nas.local",
    credentials: SMBCredentials(user: "me", password: password)
)
```

The host is a name or an address, without `smb://`. Without credentials the
client signs in as the guest. The library stores nothing, so the password is
yours to keep, for example in the keychain.

Keep the client for as long as you work with the server. It keeps its
connections and uses them again. Two clients never share one, even with the same
host and user.

## Look around

```swift
for share in try await client.shares() {
    print(share.name, share.comment)
}
for item in try await client.items(in: "Movies/2026") {
    print(item.name, item.kind, item.size)
}
let item = try await client.item(at: "Movies/2026/clip.mov")
```

An ``SMBPath`` starts with the share. It can be written as a literal, and a
literal that is not a path stops the program. For a string that is made at run
time, use ``SMBPath/init(_:)``, which throws.

Items come in the server's order. Sorting and hiding are up to you. A symbolic
link is listed as a link and is not followed.

## Read a file

```swift
let file = try await client.open("Movies/2026/clip.mov")
let header = try await file.read(0..<65_536)

for try await chunk in file.chunks() {
    handle(chunk)
}
file.close()
```

The file is open on the server when `open` returns, and ``SMBFile/item`` has its
size and dates. A path that leads to no file, or to a folder or a link, throws.

``SMBFile/read(_:priority:)`` returns the whole range or throws. A range that
reaches past the end is cut at ``SMBFile/size``. <doc:ReadingMedia> says how to
read fast and how to jump.

When you have the ``SMBItem`` from a listing, you can pass it to
``SMBClient/open(_:priority:)-(SMBItem,_)`` instead. That does not ask the server
for anything, and the first read opens the file.

## Handle errors

Every method that talks to the server throws ``SMBError``, which
`errorDescription` puts into one English sentence. Decide by ``SMBError/code``:

```swift
do throws(SMBError) {
    _ = try await client.items(in: "Movies")
} catch {
    switch error.code {
    case .authenticationFailed: askForPassword()
    case .unreachable, .timedOut: offerToTryAgain()
    case .cancelled: break
    default: show(error.localizedDescription)
    }
}
```

The library has already tried again where that can help, so do not retry in a
loop. Never retry ``SMBError/Code/authenticationFailed`` by itself: a server may
lock the account after a few refused logins.

## Require encryption

A client encrypts when the server or the share demands it. To insist:

```swift
var configuration = SMBConfiguration()
configuration.encryption = .required
let client = SMBClient(host: "nas.local", credentials: credentials, configuration: configuration)
```

## Finish

``SMBClient/close()`` ends the client and its files. Releasing the last
reference does the same; an open ``SMBFile`` keeps its client alive.
