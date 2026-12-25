# Contributing

## Layout

```text
Package.swift
Sources/TrimlySMBKit/     the library
  Client/                 the public API
  Connection/             one libsmb2 context, dialling, errors, the pool, wakeups
  Media/                  reading files: the driver, its thread, window, order, turns, retries
  Metadata/               listings, attributes, the share list
  Discovery/              servers on the local network
  TrimlySMBKit.docc/      documentation
Sources/SMBProbeCore/     the measurements
Sources/smbprobe/         the command-line tool
Snippets/                 the examples the documentation shows
Tests/                    TrimlySMBKitTests, and SMBProbeTests for the tools and the examples
Tools/                    fake server, test and benchmark scripts
Examples/ProbeApp/        the measurements as an app, an Xcode project
```

Reading starts at `Client/SMBClient.swift` and `Client/SMBFile.swift`, and goes
on at the top of `Media/SMBMediaDriver.swift`.

## Testing

```sh
Tools/test.sh                   # all tests
Tools/test.sh --asan            # under AddressSanitizer
Tools/test.sh --tsan            # under ThreadSanitizer
Tools/test.sh --filter SMBPath  # further arguments go to swift test
Tools/test.sh --platforms       # compile only, for iOS, tvOS and visionOS
Tools/test.sh --example         # build the example app for iOS and tvOS
```

`Tools/test.sh` is `swift test` with one difference that matters: it fails when
the tests against the fake server were skipped. Run both sanitizers after a
change to what touches libsmb2, threads or buffers.

A fix starts with a test that fails for the reason of the fault. Tests use Swift
Testing. Prefer a pure type that can be tested without a server, such as
`SMBReadWindow`, `SMBReadOrder` or `SMBReadRetry`, and the fake server for what
happens on the wire.

## The fake server

`Tools/fake-smb-server.py` is a small SMB 2.1 server on loopback that accepts
any login. It serves a fixed tree and, under every other path, a file whose
bytes follow from their offset, so that a test can check what it got. It can
misbehave on request. Tests start it through `FakeServer`; it can also be run by
hand:

```sh
python3 Tools/fake-smb-server.py --port 24450 --control 24451 --rtt 10 --rate 20
```

and then, in another shell:

```sh
SMB_PASSWORD=any swift run smbprobe ls share --host 127.0.0.1 --port 24450 --user any
```

The top of the script lists the names that misbehave, the commands of the
control port and the options. `--content NAME=FILE` serves a real file.

To add a misbehaviour:

- One that belongs to a file: choose a prefix of its name, handle it where
  `reply` handles `bad` or `stuck`, or in `find` if it concerns opening.
- One that belongs to the server or the link and is switched during a test: add
  a command in `command`.
- Describe it in the docstring at the top, and use it from a test.

## Measuring a change

```sh
Tools/bench.sh --json /tmp/before       # with the old code
Tools/bench.sh --compare /tmp/before    # with the change
```

`Tools/bench.sh` runs `smbprobe bench` against the fake server over four links,
in about two minutes. Run it on an otherwise quiet machine, and compare the old
code with itself first to see how much that machine varies. The unlimited link
measures the processor of the fake server more than the library, and varies the
most.

Loopback says how the library uses a link, not how a real server behaves. For
that, use `smbprobe bench` against the server and `Tools/bench-device.sh` on a
device, each before and after. Run the script with `--help` for its options.

## Rules that must hold

**Who owns a context.** A libsmb2 context belongs to one thread or queue at a
time: the thread of a media connection, or the queue of a client's metadata
actor. While `SMBDialer` connects it, it belongs to the helper thread, and the
caller leaves it alone until the helper says it has returned. Nobody else calls
into libsmb2.

**Order of destruction.** libsmb2 keeps pointers to the reply object of every
request and to the memory each read fills. Destroying a context calls back
everything that is pending. So destroy the context first, and release replies
and buffers afterwards. Never destroy a context inside `smb2_service_fd`.
Callbacks only note the result down.

**The nearest deadline, and no tick.** A thread sleeps in `poll` until the
server says something, somebody signals its wakeup or the nearest deadline has
come. There is no periodic timer. Every time at which something has to happen is
in `SMBDeadlines`, computed in `SMBMediaDriver.deadlines`, and what is due is
decided by the same values. A deadline that is missing there is never kept.
`SMBMediaWaitTests` makes each way of waking up happen on its own.

**What is never logged.** No host, address, share, path, file name, user name or
password, in a log message or in an `SMBError`. Messages hold short identifiers,
offsets, status codes and durations. Messages that can repeat go through
`SMBLogBudget`. The tools take no password as an argument.

**Connections and errors.**

- One connection for each login and share; beyond the limit they take turns.
- A READ error ends the request, reopens the file or replaces the connection,
  depending on the server's status, see `SMBReplyFailure`.
- What the first CREATE of an `SMBFile` answered is its version. Every later one
  is compared with it before a READ goes out on the new handle, see
  `SMBMediaFile.isStillTheSame`. Bytes of two versions never leave one `SMBFile`.
- The time for a READ is never extended because bytes arrive: they may be those
  of another file. A slow link gets smaller READs instead, see `SMBReadSize`.
- A part of a read that was sent is repeated at most once, also when it is
  repeated in smaller parts. A refused login is
  not repeated at all.
- A symbolic link is not followed. `smb2_open_async` would follow it, and it
  keeps the size in the server's answer to itself. So files are opened with a
  CREATE of our own, see `SMBCreate`, which asks for the same otherwise.
- What was opened for a caller that has gone is closed again.
- Every socket libsmb2 opens gets `SO_NOSIGPIPE` before anything is written to
  it.

**The public API.** No libsmb2 type appears in it; the module is imported with
`internal import`. Public methods that can fail throw `SMBError`, and a
cancelled task gets `.cancelled` at once.

## Moving to a newer libsmb2

The package requires one exact version of a fork, a tag such as
`7.0.0-trimly.3`. It has to be a tag: SwiftPM does not allow a package that is
required by version to depend on a revision. To move:

1. Rebase the fork's branch onto the new upstream commit, and drop what upstream
   has taken in.
2. Put a new tag on the fork, such as `7.0.0-trimly.4`. Never move or delete an
   old one, or old versions of this package stop building.
3. Put the new version into `Package.swift` and resolve, which updates
   `Package.resolved`.
4. Check the private fields of `smb2_context` that the library reads, because
   libsmb2 does not promise them:

   | Field | Read in | Taken to mean |
   | --- | --- | --- |
   | `credits` | `SMBMediaDriver` | How much may be asked for now |
   | `hdr.command`, `hdr.status` | `SMBContext`, `SMBMetadata+Requests` | The last answer's command and status |
   | `dialect` | `SMBContext` | 0 until the negotiation is answered |
   | `seal` | `SMBContext` | The connection encrypts |
   | `enc_keys_ready`, `cypher` | `SMBContext` | The login is done; the cipher the server named |

5. Check what the library assumes about behaviour: that destroying a context
   calls back all that is pending, that `smb2_readdir` gives the entries in
   reverse, that `smb2_fh_from_file_id` makes a handle that the context frees and
   `smb2_close_async` takes, that `smb2_open_async` still sends what `SMBCreate`
   does, and how `nterror_to_errno` maps the codes that `SMBErrorMapping` decides
   by.
6. Run `Tools/test.sh`, again with `--asan` and `--tsan`, and compare
   `Tools/bench.sh` with the results from before.

The fork's product is static and TrimlySMBKit's is dynamic. Keep it so: libsmb2 is
under the LGPL, and replacing the TrimlySMBKit library is how somebody who has an
app can use another libsmb2 with it.

## Releasing

1. In `CHANGELOG.md`, put the changes under the new version and its date, and
   add the link to the release at the bottom.
2. Run `Tools/test.sh --asan` and `Tools/test.sh --tsan`.
3. Tag the commit with the bare version, such as `1.0.0`, and push the tag. A
   tag that has been pushed is never moved.
4. Make a GitHub release of the tag, with the changelog entries as its notes.
