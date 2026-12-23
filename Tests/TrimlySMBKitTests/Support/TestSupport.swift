import Foundation
import Synchronization
import Testing
@testable import TrimlySMBKit

/// Looks every 20 ms until `condition` holds, and fails the test after 30 s.
func waitUntil(_ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while true {
        if try await condition() { return }
        try #require(ContinuousClock.now < deadline, "timed out")
        try await Task.sleep(for: .milliseconds(20))
    }
}

extension SMBLogin {
    static func test(
        host: String = "127.0.0.1", port: UInt16 = 1, connectTimeout: Duration = .seconds(20),
        requestTimeout: Duration = .seconds(20), readTimeout: Duration = .seconds(60)
    ) -> SMBLogin {
        var configuration = SMBConfiguration()
        configuration.connectTimeout = connectTimeout
        configuration.requestTimeout = requestTimeout
        configuration.readTimeout = readTimeout
        return SMBLogin(
            host: host, port: port, credentials: .guest, configuration: configuration,
            log: .disabled
        )
    }
}

extension SMBWakeup {
    /// Ends a wait that nothing else has ended. Such a wait blocks its thread, so
    /// no time limit of a test reaches it.
    static func signalled(after seconds: Double) throws -> SMBWakeup {
        let wakeup = try SMBWakeup()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { wakeup.signal() }
        return wakeup
    }
}

/// What a request threw, and when it ended. Runs off the test's actor, so the
/// time is that of the request.
struct Ending: Sendable {
    let error: SMBError?
    let time: ContinuousClock.Instant

    static func of(_ request: @escaping @Sendable () async throws(SMBError) -> Void) -> EndingTask {
        EndingTask(task: Task { @concurrent in
            do throws(SMBError) {
                try await request()
                return Ending(error: nil, time: .now)
            } catch {
                return Ending(error: error, time: .now)
            }
        })
    }
}

struct EndingTask: Sendable {
    fileprivate let task: Task<Ending, Never>

    /// Cancels the request with the test, so that one that hangs fails its test
    /// at the time limit, instead of keeping it.
    var value: Ending {
        get async { await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() } }
    }

    func cancel() { task.cancel() }
}

/// Things noted down from any thread, in order.
final class Notes<Element: Sendable>: Sendable {
    private let notes = Mutex<[Element]>([])
    var all: [Element] { notes.withLock { $0 } }
    func add(_ note: Element) { notes.withLock { $0.append(note) } }
}

/// The descriptors this process has open. Other tests add to them.
func openDescriptorCount() -> Int {
    (0..<getdtablesize()).count { fcntl($0, F_GETFD) != -1 }
}

/// The labels of the connections that have a thread. Other tests add to them.
func mediaThreads() -> [String] {
    var threads: thread_act_array_t?
    var count: mach_msg_type_number_t = 0
    guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return [] }
    defer {
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[index]) }
        vm_deallocate(
            mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
            vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)
        )
    }
    return (0..<Int(count)).compactMap { index in
        guard let thread = pthread_from_mach_thread_np(threads[index]) else { return nil }
        let name = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 64) { name in
            pthread_getname_np(thread, name.baseAddress!, name.count) == 0 ? String(cString: name.baseAddress!) : ""
        }
        let prefix = "TrimlySMBKit.media."
        return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : nil
    }
}
