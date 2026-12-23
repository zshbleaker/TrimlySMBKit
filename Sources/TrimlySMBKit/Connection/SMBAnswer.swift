import Synchronization

/// The result one caller waits for. The first one given counts, so a caller can
/// be let go while the work it asked for is still being finished.
final class SMBAnswer<Value: Sendable>: Sendable {
    private enum State {
        case open
        case awaited(CheckedContinuation<Result<Value, SMBError>, Never>)
        case given(Result<Value, SMBError>)
    }

    private let state = Mutex(State.open)

    var isGiven: Bool {
        state.withLock { if case .given = $0 { true } else { false } }
    }

    /// Returns whether this was the first one.
    @discardableResult
    func give(_ result: Result<Value, SMBError>) -> Bool {
        let previous = state.withLock { state in
            let previous = state
            if case .given = previous {} else { state = .given(result) }
            return previous
        }
        switch previous {
        case .given: return false
        case .open: return true
        case .awaited(let continuation):
            continuation.resume(returning: result)
            return true
        }
    }

    /// Waits for the result. To be read once.
    var result: Result<Value, SMBError> {
        get async {
            await withCheckedContinuation { continuation in
                let given: Result<Value, SMBError>? = state.withLock { state in
                    if case .given(let result) = state { return result }
                    state = .awaited(continuation)
                    return nil
                }
                if let given { continuation.resume(returning: given) }
            }
        }
    }
}
