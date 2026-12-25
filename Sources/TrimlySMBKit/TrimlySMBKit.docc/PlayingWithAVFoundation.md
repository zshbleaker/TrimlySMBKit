# Playing with AVFoundation

Let `AVPlayer` play a file on a server.

## Overview

AVFoundation can ask your code for the bytes of an asset, through an
`AVAssetResourceLoaderDelegate`. The loader below answers from an ``SMBFile``.
The same code, with a program around it, is in
`Snippets/PlayWithAVPlayer.swift`:

```sh
SMB_HOST=nas.local SMB_USER=me SMB_PASSWORD=... swift run PlayWithAVPlayer "Movies/clip.mp4"
```

## The loader

```swift
/// Answers from an ``SMBFile`` what AVFoundation asks of an asset.
final class SMBAssetLoader: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    private let file: SMBFile
    private let queue = DispatchQueue(label: "SMBAssetLoader")
    /// One task for each request that is being answered.
    private let tasks = Mutex<[ObjectIdentifier: Task<Void, Never>]>([:])

    init(_ file: SMBFile) {
        self.file = file
    }

    deinit {
        tasks.withLock { for task in $0.values { task.cancel() } }
    }

    /// The asset to play. It does not keep its delegate, so keep the loader for
    /// as long as the asset is in use.
    func makeAsset() -> AVURLAsset {
        // A scheme that AVFoundation cannot load itself, so that it asks here.
        let url = URL(string: "smb-media:///")!.appending(path: file.path.name)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let information = request.contentInformationRequest {
            // A uniform type identifier, not a MIME type.
            let type = UTType(filenameExtension: (file.path.name as NSString).pathExtension)
            information.contentType = (type ?? .mpeg4Movie).identifier
            information.contentLength = file.size
            information.isByteRangeAccessSupported = true
            // With `false`, AVFoundation asks for much of the file twice.
            information.isEntireLengthAvailableOnDemand = true
        }
        guard let wanted = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let start = wanted.currentOffset
        let end = wanted.requestsAllDataToEndOfResource
            ? file.size : wanted.requestedOffset + Int64(wanted.requestedLength)

        let id = ObjectIdentifier(request)
        tasks.withLock { tasks in
            tasks[id] = Task { [file, weak self] in
                defer { self?.tasks.withLock { _ = $0.removeValue(forKey: id) } }
                do {
                    // In pieces, so that a cancelled request stops soon. A real
                    // player would ask for data far ahead as `.readAhead`.
                    for try await chunk in file.chunks(in: start..<end, chunkSize: 256 << 10, priority: .playback) {
                        guard !Task.isCancelled else { return }
                        request.dataRequest?.respond(with: chunk)
                    }
                    guard !Task.isCancelled else { return }
                    request.finishLoading()
                } catch {
                    // A cancelled request is not to be finished.
                    guard !Task.isCancelled else { return }
                    request.finishLoading(with: error)
                }
            }
        }
        return true
    }

    /// A player cancels often, above all when it jumps.
    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest
    ) {
        tasks.withLock { $0.removeValue(forKey: ObjectIdentifier(request)) }?.cancel()
    }
}
```

## Use it

```swift
let file = try await client.open("Movies/clip.mp4", priority: .playback)
let loader = SMBAssetLoader(file)
let player = AVPlayer(playerItem: AVPlayerItem(asset: loader.makeAsset()))
player.play()
```

## What matters

**Report on-demand access.** With `isByteRangeAccessSupported` and
`isEntireLengthAvailableOnDemand` both `true`, AVFoundation asks for what it
plays. With the second one `false`, it asks for more than half of the bytes
twice.

**The content type is a uniform type identifier**, such as `public.mpeg-4`, not
a MIME type.

**Answer in pieces.** A request can cover much of the file. Passing on chunks
as they arrive lets the player start on the first ones, and lets a cancelled
request stop soon.

**Cancel on `didCancel`.** A player cancels requests all the time, above all
when it jumps. A read that nobody cancels takes the link from the one that
matters.

**Read ahead yourself on a slow link.** With on-demand access the player buffers
very little by itself. Where the link is not much faster than the bit rate of
the media, an app needs a read-ahead of its own: keep what comes next in memory,
read it as ``SMBPriority/readAhead``, and answer the loader from there. The
example does not do that; <doc:SchedulingReads> shows the reading side of it.
