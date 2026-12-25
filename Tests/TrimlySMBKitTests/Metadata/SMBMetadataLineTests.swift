import Dispatch
import Foundation
import Synchronization
import Testing
@testable import TrimlySMBKit

/// The order of requests, without a server: the work is only noted down.
@Suite("Waiting in line for metadata", .timeLimit(.minutes(1)))
struct SMBMetadataLineTests {
    private let metadata: SMBMetadata
    private let notes = Notes<String>()

    init() { metadata = SMBMetadata(.test(), idleTimeout: .seconds(45)) }

    /// A request that notes its name when its turn comes.
    private func enqueue(
        _ name: String, on metadata: SMBMetadata? = nil, priority: @escaping @Sendable () -> SMBPriority = { .interactive }
    ) async throws -> EndingTask {
        let (metadata, notes) = (metadata ?? self.metadata, notes)
        let count = metadata.waitingCount
        let task = Ending.of { () throws(SMBError) in
            try await metadata.run(on: "share", priority: priority) { _, _ in notes.add(name) }
        }
        try await waitUntil { metadata.waitingCount == count + 1 }
        return task
    }

    /// Occupies the queue until the semaphore is signalled.
    private func hold(_ metadata: SMBMetadata? = nil) async throws -> (task: EndingTask, release: DispatchSemaphore) {
        let (metadata, entered, release) = (metadata ?? self.metadata, Notes<Bool>(), DispatchSemaphore(value: 0))
        let task = Ending.of { () throws(SMBError) in
            try await metadata.run(on: "share", priority: { .background }) { _, _ in
                entered.add(true)
                release.wait()
            }
        }
        try await waitUntil { !entered.all.isEmpty }
        return (task, release)
    }

    @Test("the highest priority goes first, in order within one")
    func priorities() async throws {
        let holder = try await hold()
        var tasks: [EndingTask] = []
        for (name, priority) in [
            ("background", .background), ("check", .batch), ("listing 1", .interactive), ("ahead", .readAhead),
            ("playback 1", .playback), ("listing 2", .interactive), ("playback 2", .playback),
        ] as [(String, SMBPriority)] {
            tasks.append(try await enqueue(name) { priority })
        }
        holder.release.signal()
        for task in tasks { #expect(await task.value.error == nil) }
        #expect(notes.all == ["playback 1", "playback 2", "listing 1", "listing 2", "check", "ahead", "background"])
    }

    @Test("a request that is raised while it waits moves up")
    func raised() async throws {
        let holder = try await hold()
        let isRaised = Atomic(false)
        let first = try await enqueue("first")
        let raised = try await enqueue("raised") { isRaised.load(ordering: .relaxed) ? .playback : .background }
        isRaised.store(true, ordering: .relaxed)
        holder.release.signal()
        _ = await (first.value, raised.value)
        #expect(notes.all == ["raised", "first"])
    }

    @Test("whoever has waited three seconds goes first")
    func patience() {
        let waiting: [(priority: SMBPriority, queued: Double)] = [
            (.background, 100), (.interactive, 101), (.playback, 102), (.playback, 103),
        ]
        #expect(SMBMetadata.next(of: waiting, at: 102.9) == 2)
        #expect(SMBMetadata.next(of: waiting, at: 103) == 0)
        #expect(SMBMetadata.next(of: Array(waiting.dropFirst()), at: 104) == 0)
        #expect(SMBMetadata.next(of: [], at: 104) == nil)
    }

    @Test("a cancelled request leaves the line at once and never runs")
    func cancelledInLine() async throws {
        let holder = try await hold()
        let waiter = try await enqueue("waiter")
        waiter.cancel()
        #expect(await waiter.value.error == SMBError(.cancelled))
        #expect(metadata.waitingCount == 0)
        holder.release.signal()
        #expect(await holder.task.value.error == nil)
        #expect(notes.all.isEmpty)
    }

    @Test("a request made by a cancelled task does not even wait")
    func alreadyCancelled() async throws {
        let holder = try await hold()
        defer { holder.release.signal() }
        let (metadata, notes) = (metadata, notes)
        let ending = await Ending.of { () throws(SMBError) in
            withUnsafeCurrentTask { $0?.cancel() }
            try await metadata.run(on: "share", priority: { .playback }) { _, _ in notes.add("ran") }
        }.value
        #expect(ending.error == SMBError(.cancelled))
        #expect(metadata.waitingCount == 0)
    }

    @Test("cancelling a running request lets the caller go and finishes the work")
    func cancelledWhileRunning() async throws {
        let (metadata, notes, entered) = (metadata, notes, Notes<Bool>())
        let release = DispatchSemaphore(value: 0)
        let running = Ending.of { () throws(SMBError) in
            try await metadata.run(on: "share", priority: { .interactive }) { _, isWanted in
                notes.add("wanted \(isWanted())")
                entered.add(true)
                release.wait()
                notes.add("wanted \(isWanted())")
            }
        }
        try await waitUntil { !entered.all.isEmpty }
        let next = try await enqueue("next")
        running.cancel()
        #expect(await running.value.error == SMBError(.cancelled))
        #expect(notes.all == ["wanted true"], "the line has to wait for work that is still running")
        release.signal()
        #expect(await next.value.error == nil)
        #expect(notes.all == ["wanted true", "wanted false", "next"])
    }

    @Test("waiting ends after the connect and request timeouts, without disturbing the request ahead")
    func timedOutInLine() async throws {
        let metadata = SMBMetadata(
            .test(connectTimeout: .milliseconds(50), requestTimeout: .milliseconds(100)), idleTimeout: .seconds(45)
        )
        let holder = try await hold(metadata)
        let started = ContinuousClock.now
        let waiter = try await enqueue("waiter", on: metadata)
        let ending = await waiter.value
        #expect(ending.error == SMBError(.timedOut))
        #expect(ending.time - started >= .milliseconds(140))
        #expect(metadata.waitingCount == 0)
        holder.release.signal()
        #expect(await holder.task.value.error == nil)
        let later = Ending.of { () throws(SMBError) in try await metadata.run(on: "share", priority: { .interactive }) { _, _ in } }
        #expect(await later.value.error == nil)
        #expect(notes.all.isEmpty)
    }

    @Test("closing ends everybody in line")
    func closed() async throws {
        let holder = try await hold()
        let waiters = [try await enqueue("one"), try await enqueue("two")]
        metadata.login.close()
        metadata.loginClosed()
        holder.release.signal()
        for waiter in waiters { #expect(await waiter.value.error == SMBError(.closed)) }
        #expect(notes.all.isEmpty)
    }

    @Test("many requests at once all have their turn")
    func crowd() async throws {
        let metadata = metadata
        let sum = Counter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<500 {
                group.addTask {
                    try? await metadata.run(on: "share", priority: { SMBPriority.allCases[index % SMBPriority.allCases.count] }) { _, _ in
                        _ = sum.value.add(1, ordering: .relaxed)
                    }
                }
            }
        }
        #expect(sum.value.load(ordering: .relaxed) == 500)
        #expect(metadata.waitingCount == 0)
    }
}

/// In a class, because Swift 6.3 refuses a task group whose tasks capture a local
/// `Atomic`.
private nonisolated final class Counter: Sendable {
    let value = Atomic(0)
}
