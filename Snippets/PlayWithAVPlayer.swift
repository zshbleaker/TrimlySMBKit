// Plays a file on an SMB server with AVPlayer, muted, until pictures have come.
//
//   SMB_HOST=nas.local SMB_USER=me SMB_PASSWORD=... \
//       swift run PlayWithAVPlayer "Movies/clip.mp4"

import AVFoundation
import Foundation
import Synchronization
import TrimlySMBKit
import UniformTypeIdentifiers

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

// With `isEntireLengthAvailableOnDemand`, the player buffers very little by
// itself. On a link that is not much faster than the media's bit rate, an app
// has to read ahead of the player on its own; this example does not.

let environment = ProcessInfo.processInfo.environment
guard CommandLine.arguments.count == 2, let host = environment["SMB_HOST"] else {
    print("Set SMB_HOST, SMB_USER and SMB_PASSWORD, and name a file as share/folder/name.")
    exit(2)
}
let client = SMBClient(
    host: host,
    port: environment["SMB_PORT"].flatMap { UInt16($0) } ?? 445,
    credentials: SMBCredentials(user: environment["SMB_USER"] ?? "guest", password: environment["SMB_PASSWORD"] ?? "")
)
let file = try await client.open(SMBPath(CommandLine.arguments[1]), priority: .playback)
let loader = SMBAssetLoader(file)

let item = AVPlayerItem(asset: loader.makeAsset())
let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
item.add(output)
let player = AVPlayer(playerItem: item)
player.isMuted = true
player.play()

var frames = 0
let deadline = ContinuousClock.now + .seconds(30)
while frames < 30, item.status != .failed, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
    let time = item.currentTime()
    guard output.hasNewPixelBuffer(forItemTime: time),
          output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil else { continue }
    frames += 1
}
player.pause()
print("frames=\(frames) seconds=\(String(format: "%.1f", item.currentTime().seconds))")
if let error = item.error { print(error.localizedDescription) }
exit(frames > 0 ? 0 : 1)
