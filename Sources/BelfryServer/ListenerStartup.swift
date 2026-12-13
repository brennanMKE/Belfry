// ListenerStartup.swift

import Foundation
import HTTPCore
import Synchronization

/// Fires once; every `wait` returns after that.
final class OnceSignal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func fire() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.fired else { return [] }
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

/// What came first while a server bound its listener.
enum ListenerStart: Sendable {
    case ready([TransportAddress])
    case failed(any Error)
    case deadline
    case stopped
}

enum ListenerStartup {
    /// Races `ready` (a server's `waitUntilRunning`) against `deadline` and `stopping`. The
    /// losers are left to finish on their own: an `NWListener` stuck in setup never resumes
    /// `waitUntilRunning` (issue 0073), so nothing may wait for it.
    static func first(ready: @escaping @Sendable () async throws -> [TransportAddress],
                      deadline: @escaping @Sendable () async -> Void, stopping: OnceSignal) async -> ListenerStart {
        let pending = Mutex<CheckedContinuation<ListenerStart, Never>?>(nil)
        let racers = Mutex<[Task<Void, Never>]>([])
        let start = await withCheckedContinuation { continuation in
            pending.withLock { $0 = continuation }
            @Sendable func finish(_ start: ListenerStart) {
                pending.withLock { $0.take() }?.resume(returning: start)
            }
            let tasks = [
                Task {
                    do { finish(.ready(try await ready())) } catch { finish(.failed(error)) }
                },
                Task {
                    await deadline()
                    if !Task.isCancelled { finish(.deadline) }
                },
                Task {
                    await stopping.wait()
                    finish(.stopped)
                },
            ]
            racers.withLock { $0 = tasks }
        }
        for racer in racers.withLock({ $0 }) { racer.cancel() }
        return start
    }
}
