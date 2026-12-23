import Foundation
import SMBProbeCore
import TrimlySMBKit

/// `get`.
extension SMBProbe {
    /// Copies a file. It is written beside its destination and moved there when
    /// it is complete, so that a failure leaves no partial file and keeps what
    /// was there before.
    static func download(
        _ path: SMBPath, to output: String?, replacing: Bool, _ client: SMBClient
    ) async throws {
        let destination = output ?? path.name
        var information = Darwin.stat()
        if lstat(destination, &information) == 0 {
            guard information.st_mode & S_IFMT != S_IFDIR else {
                throw CommandError("\(destination) is a folder; name a file with -o.")
            }
            guard replacing else {
                throw CommandError("\(destination) already exists; use --force to replace it.")
            }
        }

        let file = try await client.open(path)
        defer { file.close() }
        let partial = "\(destination).partial-\(UUID().uuidString.prefix(8))"
        let descriptor = open(partial, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw CommandError.system("Could not create \(destination)") }
        var isComplete = false
        defer {
            close(descriptor)
            if !isComplete { unlink(partial) }
            Terminal.endProgress()
        }

        let clock = ContinuousClock()
        let start = clock.now
        var shown = start
        var written: Int64 = 0
        for try await chunk in file.chunks() {
            try write(chunk, to: descriptor, destination)
            written += Int64(chunk.count)
            if Terminal.showsProgress, clock.now - shown >= .milliseconds(200) {
                shown = clock.now
                let rate = Double(written) / ((shown - start) / .seconds(1)) / 1e6
                Terminal.progress(String(
                    format: "%3.0f %%  %.1f of %.1f MB  %.1f MB/s",
                    Double(written) / Double(max(file.size, 1)) * 100,
                    Double(written) / 1e6, Double(file.size) / 1e6, rate
                ))
            }
        }
        // The last chunk may have been the answer to a cancelled loop.
        try Task.checkCancellation()

        let moved = replacing ? rename(partial, destination) : renamex_np(partial, destination, UInt32(RENAME_EXCL))
        guard moved == 0 else { throw CommandError.system("Could not write \(destination)") }
        isComplete = true
    }

    private static func write(_ data: Data, to descriptor: Int32, _ destination: String) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw CommandError.system("Could not write \(destination)") }
                offset += count
            }
        }
    }
}
