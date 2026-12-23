import AVFoundation
import Foundation
import Testing

/// `Snippets/PlayWithAVPlayer.swift`, the example the documentation shows: that
/// `AVPlayer` gets pictures through it from a file on the fake server.
@Suite("The AVPlayer example", .timeLimit(.minutes(3)))
struct SnippetTests {
    @Test("plays a video from the fake server", .enabled(if: ProbeServerProcess.isSupported))
    func plays() async throws {
        #if os(macOS)
        let video = URL.temporaryDirectory.appending(path: "snippet-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: video) }
        try await Self.makeVideo(at: video)
        let server = try ProbeServerProcess(arguments: ["--content", "clip.mp4=\(video.path)", "--rtt", "5"])
        defer { server.stop() }

        // SwiftPM builds snippets along with the tests, into the same folder.
        let products = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
        let process = Process(), output = Pipe()
        process.executableURL = products.appending(path: "PlayWithAVPlayer")
        process.arguments = ["share/clip.mp4"]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["SMB_HOST": "127.0.0.1", "SMB_PORT": "\(server.port)", "SMB_USER": "someone", "SMB_PASSWORD": "secret"]
        ) { _, new in new }
        process.standardOutput = output
        let status = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }
            // It gives up by itself after 30 s of playing; this is for one that
            // never gets that far.
            DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
                if process.isRunning { process.terminate() }
            }
        }
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(status == 0, "\(printed)")
        #expect(printed.contains("frames=30 "), "\(printed)")
        #endif
    }

    @Test("the article shows the loader as it is")
    func article() throws {
        var root = URL(filePath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() } // the target, Tests, the package
        let snippet = try String(
            contentsOf: root.appending(path: "Snippets/PlayWithAVPlayer.swift"), encoding: .utf8
        )
        let article = try String(
            contentsOf: root.appending(path: "Sources/TrimlySMBKit/TrimlySMBKit.docc/PlayingWithAVFoundation.md"),
            encoding: .utf8
        )
        let shown = try #require(article.split(separator: "## The loader\n\n```swift\n").last?
            .split(separator: "```").first)
        #expect(shown.count > 1_000)
        #expect(snippet.contains(shown))
    }

    private final class Marker {}

    /// Four seconds of noise as H.264, a few megabytes, so that playing it takes
    /// many requests.
    private static func makeVideo(at url: URL) async throws {
        let (width, height) = (640, 360)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<120 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &made)
            let buffer = try #require(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            arc4random_buf(CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            try #require(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }
}
