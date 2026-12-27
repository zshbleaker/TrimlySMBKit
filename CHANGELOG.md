# Changelog

All notable changes to this project are written down here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [1.2.3] - 2026-12-27

### Added

- SMBClient.isValidHost(_:) checks a host without signing in or resolving names.

- Documentation for a caller that schedules its reads itself, with a cache,
  read-ahead and priorities of its own: the article "Scheduling reads yourself"
  and `Snippets/ScheduleReads.swift`.

## [1.2.2] - 2026-12-23

### Changed

- The package runs on iOS 18, macOS 15, tvOS 18 and visionOS 2 and later. Until
  now it asked for version 26 of each. Nothing else changes.

## [1.2.1] - 2026-12-23

### Added

- `SMBError.Code.fileChanged`: the path leads to another version of the file than
  the one that was opened. Code with an exhaustive `switch` over `SMBError.Code`
  has to handle the new case.

### Changed

- `SMBFile.chunks` requests chunks below 64 KiB together, about 64 KiB at a time,
  instead of each by itself, and has at most 128 requests ahead. An error can
  therefore come up to 64 KiB before the place it is about. Larger chunks are
  requested as before.

### Fixed

- An `SMBFile` no longer returns bytes of two files. When a connection or a handle
  was lost and another file had taken the path, reads went on in the new one. Now
  the kind, the size and the modification date are compared with those of the
  first opening before anything is read, and when they differ, this and every
  later read of the file throws `fileChanged`. That includes a file that has grown
  because it is still being written. Other files on the connection go on.
- Reads finish on a link that needs longer than
  `SMBConfiguration.requestTimeout` for 256 KiB, which is below about 32 KB/s by
  default. They threw `timedOut` after two attempts although bytes kept coming.
  Such a link now gets requests of 64 KiB, one at a time for each file. Nothing
  changes on faster links.
- Idle connections for listings and attributes are closed after
  `SMBConnectionPool.idleTimeout` also while the client works on another share.
  Until now a long listing, or a line that was never empty, kept all of them.
- `SMBFile.chunks` with a very large `chunkSize` no longer traps when the range
  does not start at 0.

## [1.2.0] - 2026-12-23

### Changed

- libsmb2 is linked into the TrimlySMBKit library. An app ships only
  `TrimlySMBKit.framework`, and a tool built with `swift build` needs only
  `libTrimlySMBKit.dylib` beside it. Remove `libsmb2.framework` where you embed it
  yourself, and do not link libsmb2 a second time. The API is the same.

## [1.1.0] - 2026-12-23

### Changed

- The `TrimlySMBKit` product is a dynamic library. An app now ships
  `TrimlySMBKit.framework` beside `libsmb2.framework`, and a tool built with
  `swift build` needs `libTrimlySMBKit.dylib` beside it. The API is the same.

## [1.0.2] - 2026-12-23

### Added

- `SMBPriority.batch`, between `readAhead` and `interactive`: somebody waits, but
  for one of many, such as a picture for each file of a folder. While interactive
  reads wait too, batch reads together get about a quarter of what those get. The
  quarter of the connection that interactive reads have beside a player is now for
  both. Without batch reads, nothing changes. Code with an exhaustive `switch` over
  `SMBPriority` has to handle the new case.

## [1.0.1] - 2026-12-23

### Changed

- Connections for listings and attributes are closed after
  `SMBConnectionPool.idleTimeout`, like those for files. They were kept for as
  long as their client, one for each share that had ever been listed.

### Fixed

- `SMBConfiguration.readTimeout` counts only while the connection delivers
  nothing. Reads that wait behind many others on a slow connection finish
  instead of throwing `timedOut`.
- A file that opened slowly, from a disk that had to spin up for example, no
  longer leaves its connection with too large a `SMBFile.readWindow`, behind
  which everything urgent had to wait.
- `SMBConfiguration.requestTimeout` no longer limits a listing as a whole, only
  the time without any part of the answer. A long folder can be listed over a
  slow link, and requests that wait behind it do not time out meanwhile.

## [1.0.0] - 2026-12-23

### Added

- `SMBClient`: the share list, folder listings and attributes, on connections
  that carry nothing else.
- `SMBFile`: reading any range, pipelined, with a priority for each read;
  `chunks(in:chunkSize:priority:)` for reading in order with a bounded
  read-ahead. Opening a path takes one login and one request, whose answer has
  the size and the dates (`SMBFile.item`).
- `SMBConnectionPool`: one connection for each client and share, a limit for
  each server, idle timeout. Several files are opened at the same time.
- Recovery from lost connections, and configurable connect, request and read
  time limits.
- Encryption when the server requires it, or always.
- `SMBServerBrowser`: servers announced by Bonjour, and a scan of the local
  subnet with NetBIOS names.
- `SMBLog`: log messages without hosts, shares, paths or user names.
- DocC documentation, and an `AVPlayer` example in `Snippets/`.
- `smbprobe`, `Examples/ProbeApp`, a fake SMB server for tests and benchmark
  scripts.

[1.2.2]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.2.2
[1.2.1]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.2.1
[1.2.0]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.2.0
[1.1.0]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.1.0
[1.0.2]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.0.2
[1.0.1]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.0.1
[1.0.0]: https://github.com/zshbleaker/TrimlySMBKit/releases/tag/1.0.0
