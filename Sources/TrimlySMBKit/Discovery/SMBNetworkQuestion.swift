import Foundation
import Network
import Synchronization

/// One question to the network over a connection of its own. The first answer,
/// the time limit or cancellation ends it, and each closes the connection.
enum SMBNetworkQuestion {
    private static let queue = DispatchQueue(label: "TrimlySMBKit.discovery")

    /// - Parameters:
    ///   - otherwise: the answer when the limit passes or the task is cancelled.
    ///   - listen: sets the connection's handlers, which call `answer`.
    static func ask<Answer: Sendable>(
        over connection: NWConnection,
        within limit: Duration,
        otherwise: Answer,
        _ listen: (NWConnection, _ answer: @escaping @Sendable (Answer) -> Void) -> Void
    ) async -> Answer {
        let pending = Pending<Answer>(connection)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard pending.wait(continuation) else { return }
                // Weakly: the connection keeps its handlers, and `pending`
                // keeps the connection. The cancellation handler below keeps
                // `pending` for as long as an answer is waited for.
                listen(connection) { [weak pending] in pending?.end($0) }
                connection.start(queue: queue)
                let (seconds, attoseconds) = limit.components
                pending.end(otherwise, after: Double(seconds) + Double(attoseconds) * 1e-18, on: queue)
            }
        } onCancel: {
            pending.end(otherwise)
        }
    }

    /// Shared by the connection's callbacks, the deadline and cancellation,
    /// any of which can come first, also before the question is put.
    private final class Pending<Answer: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Answer, Never>?
            var answer: Answer?
            var deadline: DispatchWorkItem?
        }

        private let state = Mutex(State())
        private let connection: NWConnection

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        /// False when the answer is there already, and has been given.
        func wait(_ continuation: CheckedContinuation<Answer, Never>) -> Bool {
            let answer = state.withLock { state -> Answer? in
                if state.answer == nil { state.continuation = continuation }
                return state.answer
            }
            guard let answer else { return true }
            continuation.resume(returning: answer)
            return false
        }

        func end(_ answer: Answer, after seconds: Double, on queue: DispatchQueue) {
            state.withLock { state in
                guard state.answer == nil else { return }
                // Made in here, where it cannot escape the lock that guards it.
                let deadline = DispatchWorkItem { [weak self] in self?.end(answer) }
                state.deadline = deadline
                queue.asyncAfter(deadline: .now() + seconds, execute: deadline)
            }
        }

        func end(_ answer: Answer) {
            let (isFirst, continuation) = state.withLock { state -> (Bool, CheckedContinuation<Answer, Never>?) in
                guard state.answer == nil else { return (false, nil) }
                state.answer = answer
                state.deadline?.cancel()
                state.deadline = nil
                defer { state.continuation = nil }
                return (true, state.continuation)
            }
            guard isFirst else { return }
            connection.cancel()
            continuation?.resume(returning: answer)
        }
    }
}

/// Whether something takes connections on port 445.
enum SMBPortProbe {
    /// With `expecting`, the connection also has to end up at that IPv4 address,
    /// which tells whether a host name leads there.
    static func reaches(_ host: String, port: UInt16 = 445, expecting: String? = nil) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let parameters = NWParameters.tcp
        // The addresses compared are IPv4 ones, also for a host that has both.
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        return await SMBNetworkQuestion.ask(over: connection, within: .milliseconds(1_500), otherwise: false) {
            connection, answer in
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready:
                    guard let expecting else { return answer(true) }
                    guard case .hostPort(.ipv4(let address), _) = connection?.currentPath?.remoteEndpoint else {
                        return answer(false)
                    }
                    answer("\(address)" == expecting)
                case .failed, .cancelled:
                    answer(false)
                default:
                    break
                }
            }
        }
    }
}
