# Connections and time limits

What the library opens, what it does when a connection is lost, and how long it
waits.

## Which connections exist

The server sees more than one connection:

- **Listings and attributes** go over connections of each client, one for each
  share it asks about, and one for the share list. Requests run one at a time.
- **Files** are opened and read over connections of an ``SMBConnectionPool``.
  All files a client has open on one share use one of them.

So a folder that hangs does not stop a playing file. An app that opens a file by
its path and never lists a folder has one connection.

A pool opens at most ``SMBConnectionPool/maximumConnectionsPerServer``
connections for files to one server, four by default. More shares or clients
than that take turns, and every turn costs a new login.
``SMBConnectionPool/shared`` serves all clients that are not given a pool of
their own.

A connection that nothing uses is closed after ``SMBConnectionPool/idleTimeout``,
45 seconds by default: one for files when it has had no open file for that long,
one for listings and attributes when it has had no request. The next request
connects again.

## When a connection is lost

- A read is repeated on a new connection without the caller noticing. A part of
  a read that was already on its way is repeated once; the next loss ends the
  read with the error.
- Open files are opened again by their path. One that is another version by then
  is not read any further: its reads throw ``SMBError/Code/fileChanged``, see
  <doc:ReadingMedia>.
- A listing or query is repeated once, and so is opening an ``SMBPath``. A
  connect that timed out is not.
- A refused login is not repeated.
- The trouble of one file, such as a damaged sector or a locked range, ends the
  read that met it and nothing else.

## Time limits

| Limit | Default | What it covers |
| --- | --- | --- |
| ``SMBConfiguration/connectTimeout`` | 10 s, 60 s on tvOS | Name lookup and handshake of one connection |
| ``SMBConfiguration/requestTimeout`` | 8 s | One request on an open connection. Twice that for a read when the connection is answering others. For a listing or query, the time without any part of the answer |
| ``SMBConfiguration/readTimeout`` | 40 s, 150 s on tvOS | How long a read waits while the connection delivers nothing, to it or to others: connecting, opening the file and a retry included. Also opening an ``SMBPath`` |

A listing or query that waits behind others gives up when the server has been
silent for `connectTimeout` plus `requestTimeout`. A long folder takes as long as
its entries keep coming. Reading has no limit on the whole. A large range, or a
read behind many others on a slow connection, takes as long as it takes, while
the connection gets on.

The limits are longer on tvOS because a sleeping NAS can take 40 seconds to
accept a connection from an Apple TV.

```swift
var configuration = SMBConfiguration()
configuration.connectTimeout = .seconds(30)
configuration.readTimeout = .seconds(90)
```

Keep `readTimeout` above twice `connectTimeout` and `requestTimeout` together,
or a read can give up before its second attempt has had its time.

## Background and network changes

The library does not watch the network or the app's state. Tell it:

- **Going to the background:** ``SMBClient/closeIdleConnections()``. It closes
  what nothing uses, and the next request connects again. Connections with open
  files stay until they are closed.
- **The network has changed:** ``SMBClient/reconnect()``. Every connection is
  replaced, open files stay open unless they have changed, and reads that are on
  their way are tried again. `NWPathMonitor` tells you when.

Without these calls a dead connection is still found out, by a request that
fails or times out, or by TCP keepalive, and replaced.

## Closing

``SMBClient/close()`` is for good: everything that runs or waits, and everything
later, throws ``SMBError/Code/closed``. It returns at once.

## Logging

A pool logs to the unified logging system, subsystem `TrimlySMBKit`. Give it an
``SMBLog`` of your own to see the messages elsewhere, or ``SMBLog/disabled``.
The messages hold no host, share, path or user name.

```swift
let pool = SMBConnectionPool(log: SMBLog(minimumLevel: .debug) { level, message in
    print(level, message)
})
let client = SMBClient(host: "nas.local", credentials: credentials, pool: pool)
```
