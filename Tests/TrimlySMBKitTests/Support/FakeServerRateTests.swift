import Foundation
import Testing
@testable import TrimlySMBKit

/// The link rate that benchmarks rely on. One at a time: each case measures.
/// A busy machine can slow down any one measurement, so one of three has to be
/// right. A server that keeps time badly is wrong in all of them.
///
/// 110 MB/s is not asked for: a three-core GitHub runner tops out near 100 MB/s
/// on loopback, so every attempt fails the 10 % band even when the server is
/// keeping time (MEASURED: 94 / 97 / 99 MB/s for a requested 110).
@Suite("Fake SMB server link rate", .serialized, .timeLimit(.minutes(2)))
struct FakeServerRateTests {
    @Test("delivers what it was told, within 10 %", .needsFakeServer, arguments: [5.0, 20, 60])
    func rate(megabytesPerSecond: Double) async throws {
        let server = try await FakeServer.start(arguments: ["--rate", "\(megabytesPerSecond)"])
        defer { server.stop() }
        var delivered: [Double] = []
        for _ in 0..<3 {
            delivered.append(try await measure(server, megabytesPerSecond))
            if abs(delivered[delivered.count - 1] / megabytesPerSecond - 1) <= 0.1 { return }
        }
        Issue.record("delivered \(delivered) MB/s")
    }

    /// One second's worth, after half a second to settle: the connection is made
    /// and the window has grown.
    private func measure(_ server: FakeServer, _ megabytesPerSecond: Double) async throws -> Double {
        let client = server.client()
        defer { client.close() }
        let file = try await client.open(known: "video.mov")
        let settling = Int(megabytesPerSecond * 500_000)
        let measured = Int(megabytesPerSecond * 1_000_000)
        var received = 0
        var start: ContinuousClock.Instant?
        var counted = 0
        // Keep two full blocks in flight even before the adaptive window grows.
        // Small chunks can starve the server while the client is descheduled.
        for try await chunk in file.chunks(in: 0..<Int64(settling + measured + (4 << 20)), chunkSize: SMBReadWindow.quantum) {
            received += chunk.count
            if let start {
                counted += chunk.count
                if counted >= measured {
                    return Double(counted) / ((ContinuousClock.now - start) / .seconds(1)) / 1e6
                }
            } else if received >= settling {
                start = .now
            }
        }
        throw FakeServer.Failure(description: "the file ended before the measurement did")
    }
}
