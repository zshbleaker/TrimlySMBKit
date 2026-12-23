import Foundation

/// The reads of one pass through ``SMBFile/Chunks``: those that are out, in the
/// order of the file, and where the next one starts.
///
/// Dropping it cancels what is out, which is how a loop that is left early ends
/// its reads.
final class SMBReadAhead {
    private let chunks: SMBFile.Chunks
    private var next: Int64
    private var reads: [SMBRead] = []

    init(_ chunks: SMBFile.Chunks) {
        self.chunks = chunks
        next = chunks.range.lowerBound
    }

    deinit { stop() }

    /// The next chunk, `nil` after the last one and after an error.
    func chunk() async throws(SMBError) -> Data? {
        do throws(SMBError) {
            guard !Task.isCancelled else { throw SMBError(.cancelled) }
            try fill()
            guard let first = reads.first else { return nil }
            let data = try await first.data
            reads.removeFirst()
            // Now, and not when the next chunk is wanted, so that the connection
            // has something to do while this one is being used.
            if next < chunks.range.upperBound { try fill() }
            return data
        } catch {
            stop()
            throw error
        }
    }

    /// Asks for more until the window is covered. At least two reads, or the
    /// connection would have nothing to do between one chunk and the next.
    private func fill() throws(SMBError) {
        while next < chunks.range.upperBound {
            let ahead = reads.reduce(0) { $0 + $1.range.count }
            guard reads.count < 2 || ahead < chunks.file.readWindow else { return }
            let end = min(next + Int64(chunks.chunkSize), chunks.range.upperBound)
            reads.append(try chunks.file.start(next..<end, chunks.priority))
            next = end
        }
    }

    private func stop() {
        next = chunks.range.upperBound
        for read in reads { read.cancel() }
        reads.removeAll()
    }
}
