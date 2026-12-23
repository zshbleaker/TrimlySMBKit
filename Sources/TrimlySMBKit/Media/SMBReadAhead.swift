import Foundation

/// The reads of one pass through ``SMBFile/Chunks``: those that are out, in the
/// order of the file, and where the next one starts.
///
/// Small chunks are cut from larger reads. A request for each would cost the
/// server and this side the same for a few bytes as for many.
///
/// Dropping it cancels what is out, which is how a loop that is left early ends
/// its reads.
final class SMBReadAhead {
    /// The most reads that are out at once. With 64 KiB each they fill the largest
    /// window.
    static let maximumCount = SMBReadWindow.ceiling / SMBReadSize.small

    private let chunks: SMBFile.Chunks
    /// What one read asks for, always whole chunks.
    private let readCount: Int
    /// Where the next read starts.
    private var next: Int64
    /// A ring: read number `n` is at `n % maximumCount`, from `first` up to `end`.
    private var reads: [SMBRead?] = Array(repeating: nil, count: maximumCount)
    private var (first, end) = (0, 0)
    /// What has arrived and not been handed out, from `used` on.
    private var arrived = Data()
    private var used = 0

    init(_ chunks: SMBFile.Chunks) {
        self.chunks = chunks
        next = chunks.range.lowerBound
        readCount = chunks.chunkSize * max(SMBReadSize.small / chunks.chunkSize, 1)
    }

    deinit { stop() }

    /// The next chunk, `nil` after the last one and after an error.
    func chunk() async throws(SMBError) -> Data? {
        do throws(SMBError) {
            guard !Task.isCancelled else { throw SMBError(.cancelled) }
            if used == arrived.count {
                try fill()
                guard let read = reads[first % Self.maximumCount] else { return nil }
                arrived = try await read.data
                used = 0
                reads[first % Self.maximumCount] = nil
                first += 1
                // Now, and not when the next read is wanted, so that the
                // connection has something to do while this one is being used.
                try fill()
            }
            return cut()
        } catch {
            stop()
            throw error
        }
    }

    /// The next chunk of what has arrived. A part is copied: as a slice it would
    /// not start at index 0, and would keep all of the read in memory.
    private func cut() -> Data {
        let count = min(chunks.chunkSize, arrived.count - used)
        defer {
            used += count
            if used == arrived.count { (arrived, used) = (Data(), 0) }
        }
        return count == arrived.count ? arrived : Data(arrived[used..<used + count])
    }

    /// Asks for more until the window is covered. At least two reads, or the
    /// connection would have nothing to do between one and the next.
    private func fill() throws(SMBError) {
        while next < chunks.range.upperBound, end - first < Self.maximumCount {
            // The reads follow each other without a gap.
            let ahead = next - (reads[first % Self.maximumCount]?.range.lowerBound ?? next)
            guard end - first < 2 || ahead < chunks.file.readWindow else { return }
            guard !Task.isCancelled else { throw SMBError(.cancelled) }
            // Not `next + readCount`, which can be more than there are numbers.
            let count = min(Int64(readCount), chunks.range.upperBound - next)
            reads[end % Self.maximumCount] = try chunks.file.start(next..<next + count, chunks.priority)
            end += 1
            next += count
        }
    }

    private func stop() {
        next = chunks.range.upperBound
        for index in reads.indices {
            reads[index]?.cancel()
            reads[index] = nil
        }
        (first, end) = (0, 0)
        (arrived, used) = (Data(), 0)
    }
}
