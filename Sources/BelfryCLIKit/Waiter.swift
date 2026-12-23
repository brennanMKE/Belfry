// Waiter.swift

import BelfryProtocol
import Foundation

enum WaitEvent: Sendable {
    case frame(StreamFrame)
    case ended(String?)
    case quiet(Int)
    case timeout
}

enum WaitOutcome: Equatable {
    case exited(Int32)
    case attention(TerminalAttention)
    case matched(String)
    case quiet
    case acked
    case failed(String)
}

enum WaitDecision {
    case keepWaiting
    /// Restart the quiet timer, when there is one.
    case armQuiet
    case done(WaitOutcome)
}

/// Reads a stream's frames until `decide` says done, the overall timeout passes (exit 4), or
/// no output arrives for `quiet`. Frames and timers meet in one queue, so nothing polls.
struct Waiter {
    let stream: any LocalTierStream
    let sleep: @Sendable (Duration) async throws -> Void
    let timeout: Duration
    let quiet: Duration?

    func run(start: () async throws -> Void, decide: (WaitEvent) -> WaitDecision) async throws -> WaitOutcome {
        let (events, sink) = AsyncStream<WaitEvent>.makeStream()
        let frames = stream.frames
        let reader = Task {
            do {
                for try await frame in frames { sink.yield(.frame(frame)) }
                sink.yield(.ended(nil))
            } catch {
                sink.yield(.ended("\(error)"))
            }
        }
        let sleep = sleep
        let timeout = timeout
        let timer = Task {
            do {
                try await sleep(timeout)
                sink.yield(.timeout)
            } catch {}
        }
        var quietTimer: Task<Void, Never>?
        var generation = 0
        func finish() async {
            reader.cancel()
            timer.cancel()
            quietTimer?.cancel()
            sink.finish()
            // Outside this task: a wait on several terminals cancels the losers, and a socket
            // stream closed from a cancelled task took 5 s to return.
            let stream = stream
            await Task { await stream.close() }.value
        }

        do {
            try await start()
        } catch {
            await finish()
            throw error
        }
        for await event in events {
            if case .quiet(let fired) = event, fired != generation { continue }
            if case .timeout = event {
                await finish()
                throw CLIFailure(code: .timedOut, message: "timed out after \(Format.seconds(timeout))")
            }
            switch decide(event) {
            case .keepWaiting:
                if case .ended(let why) = event {
                    await finish()
                    return .failed("the stream ended" + (why.map { ": \($0)" } ?? ""))
                }
            case .armQuiet:
                guard let quiet else { continue }
                quietTimer?.cancel()
                generation += 1
                let armed = generation
                quietTimer = Task {
                    do {
                        try await sleep(quiet)
                        sink.yield(.quiet(armed))
                    } catch {}
                }
            case .done(let outcome):
                await finish()
                return outcome
            }
        }
        await finish()
        return .failed("the stream ended")
    }
}
