import Foundation
import Synchronization
import Testing
@testable import TrimlySMBKit

/// The driver without its thread and without a server: the name lookup ends when
/// the test says so, and the connect itself never runs.
@Suite("Media driver", .timeLimit(.minutes(1)))
struct SMBMediaDriverTests {
    private final class Rig {
        private(set) var dials = 0
        private(set) var driver: SMBMediaDriver!

        init(idleTimeout: Duration = .seconds(45)) {
            driver = SMBMediaDriver(label: "test", idleTimeout: idleTimeout, log: .disabled) { [unowned self] _ in
                dials += 1
            }
        }

        func read(_ file: SMBMediaFile, _ priority: SMBPriority = .playback, at instant: Double? = nil) throws -> SMBRead {
            let read = try SMBRead(0..<1_000, of: file, priority: priority)
            driver.step([.read(read)], at: instant)
            return read
        }

        /// Waits for time alone. A forgotten deadline would be a wait without end.
        func wait() throws {
            let started = SMBClock.now
            driver.wait(or: try .signalled(after: 10))
            #expect(SMBClock.now - started < 5, "nothing ended the wait")
            driver.step([])
        }
    }

    private func file(_ login: SMBLogin = .test(host: "nas.invalid"), share: String = "share") -> SMBMediaFile {
        SMBMediaFile(.root(ofValidShare: share).appending(valid: "a.mov"), login: login)
    }

    private func error(of read: SMBRead) async -> SMBError.Code? {
        #expect(read.isFinished)
        guard read.isFinished else { return nil }
        do throws(SMBError) { _ = try await read.data } catch { return error.code }
        return nil
    }

    @Test("a read is given up while the name is looked up, and the next one uses the same lookup")
    func abandonedDial() async throws {
        let rig = Rig()
        let file = file()
        let first = try rig.read(file)
        #expect(rig.driver.isBusy)
        first.cancel()
        rig.driver.step([])
        #expect(!rig.driver.isBusy)
        #expect(rig.driver.tree == nil)
        #expect(rig.driver.boundTree == file.tree, "the helper still has the context")

        let second = try rig.read(file)
        #expect(rig.dials == 1)
        _ = file.close()
        rig.driver.step([.close(file: file.id)])
        #expect(await error(of: second) == .closed)
        #expect(rig.dials == 1)
        rig.driver.step([.dialled(0)])
        #expect(rig.driver.boundTree == nil)
    }

    @Test("a name that cannot be found is tried twice")
    func failedDial() async throws {
        let rig = Rig()
        let read = try rig.read(file())
        rig.driver.step([.dialled(-5)])
        #expect(rig.dials == 2)
        #expect(!read.isFinished)
        rig.driver.step([.dialled(-5)])
        #expect(await error(of: read) == .unreachable)
        #expect(!rig.driver.isBusy && rig.driver.boundTree == nil)
    }

    /// The same host and share, but another login.
    @Test("another client does not take over an abandoned lookup")
    func otherLogin() async throws {
        let rig = Rig()
        try rig.read(file()).cancel()
        rig.driver.step([])
        let own = file()
        let read = try rig.read(own)
        #expect(rig.dials == 1, "one helper at a time")
        rig.driver.step([.dialled(0)])
        #expect(rig.dials == 2, "the second login looks up for itself")
        #expect(rig.driver.tree == own.tree)
        own.tree.login.close()
        rig.driver.step([.disconnect(login: own.tree.login.id, whenIdle: false)])
        #expect(await error(of: read) == .closed)
        rig.driver.step([.dialled(0)])
        #expect(rig.driver.boundTree == nil)
    }

    @Test("a player goes before others when the connection is free")
    func choice() async throws {
        let rig = Rig()
        let login = SMBLogin.test(host: "nas.invalid")
        let first = try rig.read(file(login, share: "first"), .interactive)
        _ = try rig.read(file(login, share: "second"), .interactive)
        let playing = file(login, share: "third")
        _ = try rig.read(playing, .playback)
        #expect(rig.driver.tree == first.file.tree)
        first.cancel()
        rig.driver.step([.dialled(0)])
        #expect(rig.driver.tree == playing.tree)
    }

    @Test("a lookup that hangs ends its read after two connect timeouts")
    func hungDial() async throws {
        let rig = Rig()
        let started = SMBClock.now
        let read = try rig.read(file(.test(host: "nas.invalid", connectTimeout: .milliseconds(100))))
        try rig.wait()
        #expect(SMBClock.now - started >= 0.1)
        #expect(!read.isFinished)
        try rig.wait()
        #expect(SMBClock.now - started >= 0.2)
        #expect(await error(of: read) == .timedOut)
        #expect(rig.dials == 1, "a second helper would hang as well")
    }

    /// Whoever opens a path has waited for a whole connect. One who came to it
    /// later has not.
    @Test("a connect that runs out of time is not repeated for opening a path")
    func onlyConnect() async throws {
        let rig = Rig()
        let login = SMBLogin.test(host: "nas.invalid", connectTimeout: .milliseconds(100))
        func open(at instant: Double) throws -> SMBRead {
            let opening = try SMBRead(0..<0, of: file(login), waitsForOneConnect: true) { .interactive }
            rig.driver.step([.read(opening)], at: instant)
            return opening
        }
        // Advance the driver explicitly so scheduling cannot turn a late arrival
        // into a request made after the first connect already timed out.
        let first = try open(at: 0)
        let read = try rig.read(file(login), at: 0)
        let late = try open(at: 0.02)
        rig.driver.step([], at: 0.099)
        #expect(!first.isFinished)
        rig.driver.step([], at: 0.101)
        #expect(await error(of: first) == .timedOut)
        #expect(!read.isFinished && !late.isFinished)
        rig.driver.step([], at: 0.202)
        #expect(await error(of: read) == .timedOut)
        #expect(await error(of: late) == .timedOut)
    }

    @Test("a priority that is raised in line counts when the connection is free")
    func raisedPriority() async throws {
        let rig = Rig()
        let login = SMBLogin.test(host: "nas.invalid")
        let first = try rig.read(file(login, share: "first"), .interactive)
        _ = try rig.read(file(login, share: "second"), .interactive)
        let priority = Mutex(SMBPriority.background)
        let raised = try SMBRead(0..<0, of: file(login, share: "third"), waitsForOneConnect: true) {
            priority.withLock { $0 }
        }
        rig.driver.step([.read(raised)])
        priority.withLock { $0 = .playback }
        first.cancel()
        rig.driver.step([.dialled(0)])
        #expect(rig.driver.tree == raised.file.tree)
    }

    @Test("a read ends with its own timeout while the lookup goes on")
    func readTimeout() async throws {
        let rig = Rig()
        let started = SMBClock.now
        let read = try rig.read(file(.test(host: "nas.invalid", readTimeout: .milliseconds(100))))
        try rig.wait()
        #expect(SMBClock.now - started >= 0.1)
        #expect(await error(of: read) == .timedOut)
    }

    /// Neither has a read timeout that would end it here.
    @Test("a share that waits behind a lookup that hangs ends as well")
    func waitingBehindAHungDial() async throws {
        let rig = Rig()
        let login = SMBLogin.test(host: "nas.invalid", connectTimeout: .milliseconds(100))
        let first = try rig.read(file(login, share: "first"))
        let second = try rig.read(file(login, share: "second"))
        for _ in 0..<2 { try rig.wait() }
        #expect(await error(of: first) == .timedOut)
        #expect(!second.isFinished)
        for _ in 0..<2 { try rig.wait() }
        #expect(await error(of: second) == .timedOut)
        #expect(!rig.driver.isBusy)
    }

    @Test("ending the driver ends its reads")
    func end() async throws {
        let rig = Rig()
        let read = try rig.read(file())
        rig.driver.end()
        #expect(await error(of: read) == .closed)
        #expect(rig.driver.boundTree == nil)
    }

    @Test("the nearest deadline is the earliest of all", arguments: [
        \SMBDeadlines.answer, \.read, \.turn, \.idle,
    ] as [WritableKeyPath<SMBDeadlines, Double> & Sendable])
    func nearest(deadline: WritableKeyPath<SMBDeadlines, Double> & Sendable) {
        var deadlines = SMBDeadlines(answer: 5, read: 5, turn: 5, idle: 5)
        deadlines[keyPath: deadline] = 1
        #expect(deadlines.nearest == 1)
        #expect(SMBDeadlines().nearest == .infinity)
    }
}
