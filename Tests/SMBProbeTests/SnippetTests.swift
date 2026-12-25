import AVFoundation
import CryptoKit
import Foundation
import Testing

/// The programs in `Snippets/`, which the documentation shows: that they work
/// against the fake server, and that the articles show their code as it is.
@Suite("The examples of the documentation", .timeLimit(.minutes(3)))
struct SnippetTests {
    @Test("the AVPlayer example plays a video from the fake server", .enabled(if: ProbeServerProcess.isSupported))
    func plays() async throws {
        #if os(macOS)
        let video = URL.temporaryDirectory.appending(path: "snippet-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: video) }
        try await Self.makeVideo(at: video)
        let server = try ProbeServerProcess(arguments: ["--content", "clip.mp4=\(video.path)", "--rtt", "5"])
        defer { server.stop() }

        let (status, printed) = try await Self.run("PlayWithAVPlayer", on: "share/clip.mp4", of: server)
        #expect(status == 0, "\(printed)")
        #expect(printed.contains("frames=30 "), "\(printed)")
        #endif
    }

    /// Larger than the scheduler reads ahead, so that its jump back to the start
    /// leaves reads behind to cancel.
    @Test("the scheduling example reads a whole file, as it is", .enabled(if: ProbeServerProcess.isSupported))
    func schedules() async throws {
        #if os(macOS)
        let file = URL.temporaryDirectory.appending(path: "snippet-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: file) }
        var bytes = Data(count: 24 << 20 + 1_000) // the last block is a short one
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try bytes.write(to: file)
        let server = try ProbeServerProcess(arguments: ["--content", "clip.bin=\(file.path)", "--rtt", "5"])
        defer { server.stop() }

        let (status, printed) = try await Self.run("ScheduleReads", on: "share/clip.bin", of: server)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(status == 0, "\(printed)")
        #expect(printed.contains("blocks=97 sha256=\(hash)"), "\(printed)")
        #endif
    }

    @Test("an article shows the code of its example as it is", arguments: [
        ("PlayWithAVPlayer", "PlayingWithAVFoundation", "## The loader"),
        ("ScheduleReads", "SchedulingReads", "## The scheduler"),
    ])
    func article(example: String, name: String, heading: String) throws {
        var root = URL(filePath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() } // the target, Tests, the package
        let snippet = try String(
            contentsOf: root.appending(path: "Snippets/\(example).swift"), encoding: .utf8
        )
        let article = try String(
            contentsOf: root.appending(path: "Sources/TrimlySMBKit/TrimlySMBKit.docc/\(name).md"),
            encoding: .utf8
        )
        let shown = try #require(article.split(separator: "\(heading)\n\n```swift\n").last?
            .split(separator: "```").first)
        #expect(shown.count > 1_000)
        #expect(snippet.contains(shown))
    }

    #if os(macOS)
    /// Runs the program of a snippet on a file of `server`, and returns how it
    /// ended and what it printed.
    private static func run(
        _ name: String, on path: String, of server: ProbeServerProcess
    ) async throws -> (status: Int32, printed: String) {
        // SwiftPM builds snippets along with the tests, into the same folder.
        let products = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
        let process = Process(), output = Pipe()
        process.executableURL = products.appending(path: name)
        process.arguments = [path]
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
            // The examples end by themselves; this is for one that hangs.
            DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
                if process.isRunning { process.terminate() }
            }
        }
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (status, printed)
    }
    #endif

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
