// PingWaiters.swift

import Synchronization

/// Resumes a continuation once and ignores every later resume, so a callback that runs twice
/// (URLSession's ping handler can, issue 0227) can't crash a checked continuation.
final class OnceContinuation<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, any Error>?>

    init(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation = Mutex(continuation)
    }

    /// False when it had already resumed.
    @discardableResult
    func resume(with result: Result<Value, any Error>) -> Bool {
        let taken = continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }
        guard let taken else { return false }
        taken.resume(with: result)
        return true
    }

    @discardableResult
    func resume(returning value: Value) -> Bool { resume(with: .success(value)) }

    @discardableResult
    func resume(throwing error: any Error) -> Bool { resume(with: .failure(error)) }
}

/// The pings open on one WebSocket. Each resumes exactly once: when the pong (or the send's
/// error) arrives, with `CancellationError` when its task is cancelled, or with the error given
/// to `end(_:)`, after which every ping throws that error at once.
final class PingWaiters: Sendable {
    /// Sends one ping and calls `pong` when it is answered or fails; calling it more than once is
    /// harmless.
    typealias Send = @Sendable (_ pong: @escaping @Sendable ((any Error)?) -> Void) -> Void

    private struct State {
        var next: UInt64 = 0
        var open: [UInt64: OnceContinuation<Void>] = [:]
        var end: (any Error)?
    }

    private let state = Mutex(State())

    var openCount: Int { state.withLock { $0.open.count } }

    func ping(_ send: Send) async throws {
        let id = state.withLock { state in
            defer { state.next &+= 1 }
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let waiter = OnceContinuation(continuation)
                let end: (any Error)? = state.withLock { state in
                    if let end = state.end { return end }
                    state.open[id] = waiter
                    return nil
                }
                if let end {
                    waiter.resume(throwing: end)
                } else if Task.isCancelled {
                    finish(id, .failure(CancellationError()))
                } else {
                    send { [self] error in finish(id, error.map { .failure($0) } ?? .success(())) }
                }
            }
        } onCancel: {
            finish(id, .failure(CancellationError()))
        }
    }

    /// Ends every open ping with `error`, and every later one. Only the first call counts.
    func end(_ error: any Error) {
        let open = state.withLock { state -> [OnceContinuation<Void>] in
            guard state.end == nil else { return [] }
            state.end = error
            defer { state.open.removeAll() }
            return Array(state.open.values)
        }
        for waiter in open { waiter.resume(throwing: error) }
    }

    private func finish(_ id: UInt64, _ result: Result<Void, any Error>) {
        let waiter = state.withLock { $0.open.removeValue(forKey: id) }
        waiter?.resume(with: result)
    }
}
