// ListenerStartupTests.swift

#if canImport(Network)
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import HTTPCore
import HTTPServer
import NetworkTransport
import Synchronization
import Testing

/// A listener whose bind never finishes, like the `NWListener` 0070 caught stuck in setup. It
/// answers only cancellation, and says when `listen` was called.
final class StuckListener: TransportListener {
    let listening = OnceSignal()
    private let pending = Mutex<(cancelled: Bool, waiter: CheckedContinuation<TransportAddress, any Error>?)>((false, nil))

    func listen() async throws -> TransportAddress {
        listening.fire()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = pending.withLock { state in
                    if !state.cancelled { state.waiter = continuation }
                    return state.cancelled
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            pending.withLock { state in
                state.cancelled = true
                defer { state.waiter = nil }
                return state.waiter
            }?.resume(throwing: CancellationError())
        }
    }

    var cancelled: Bool { pending.withLock { $0.cancelled } }

    var connections: AsyncThrowingStream<TCPTransport, any Error> { AsyncThrowingStream { $0.finish() } }

    func close() async {}
}

/// Returns only when the calling task is cancelled.
func waitForCancellation() async {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    await withTaskCancellationHandler {
        for await _ in stream {}
    } onCancel: {
        continuation.finish()
    }
}

/// The paired-device API listener's ready deadline (issue 0073). The deadline is a closure the
/// test ends by hand, so nothing waits on the clock.
@Suite(.timeLimit(.minutes(1))) struct ListenerStartupTests {
    final class Attempts: Sendable {
        let stuck = Mutex<[StuckListener]>([])
        let made = Mutex(0)
        let madeOne = OnceSignal()
        let realFrom: Int

        init(realFrom: Int) { self.realFrom = realFrom }

        func make(host: String, port: UInt16, tls: TLSConfiguration?) throws -> ServerListener {
            let attempt = made.withLock { made in
                made += 1
                return made
            }
            madeOne.fire()
            if attempt >= realFrom {
                return .byteStream(try TCPListener(configuration: .init(host: host, port: port), tls: tls))
            }
            let listener = StuckListener()
            stuck.withLock { $0.append(listener) }
            return .byteStream(listener)
        }

        /// A stuck attempt's deadline passes once its listener is binding; a real one's never does.
        func deadline(_ attempt: Int) async {
            if attempt < realFrom, let listener = stuck.withLock({ $0.count >= attempt ? $0[attempt - 1] : nil }) {
                await listener.listening.wait()
                return
            }
            await waitForCancellation()
        }
    }

    func server(_ attempts: Attempts, tries: Int) -> BelfryServer {
        var configuration = BelfryServer.Configuration(info: ServerInfo(name: "mini", serverVersion: "test", keyHash: "00"))
        configuration.listenerAttempts = tries
        configuration.makeListener = { try attempts.make(host: $0, port: $1, tls: $2) }
        configuration.readyDeadline = { await attempts.deadline($0) }
        return BelfryServer(configuration: configuration, provider: EchoProvider(), devices: InMemoryPairedDeviceStore())
    }

    @Test func aListenerStuckInSetupIsReplacedAndTheNextOneServes() async throws {
        let attempts = Attempts(realFrom: 2)
        let api = server(attempts, tries: 3)
        let (listening, listened) = AsyncStream<[String]>.makeStream()
        let stop = OnceSignal()
        let run = Task {
            try await api.run(onListening: { listened.yield($0) }, until: { await stop.wait() })
        }
        var iterator = listening.makeAsyncIterator()
        let addresses = try #require(await iterator.next())
        #expect(attempts.made.withLock { $0 } == 2)
        #expect(attempts.stuck.withLock { $0.allSatisfy(\.cancelled) })

        let address = try #require(addresses.first)
        let (data, response) = try await URLSession.shared.data(from: try #require(URL(string: "http://\(address)/v1/info")))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try BelfryJSON.decoder().decode(ServerInfo.self, from: data).name == "mini")

        stop.fire()
        try await run.value
    }

    @Test func listenersThatNeverBindFailTheRunLoudly() async throws {
        let attempts = Attempts(realFrom: .max)
        let api = server(attempts, tries: 2)
        let stop = OnceSignal()
        defer { stop.fire() }
        do {
            try await api.run(onListening: { _ in Issue.record("nothing listens") }, until: { await stop.wait() })
            Issue.record("run should throw when no listener binds")
        } catch let error as BelfryServer.ListenerNotReady {
            #expect(error.attempts == 2)
        }
        #expect(attempts.made.withLock { $0 } == 2)
        #expect(attempts.stuck.withLock { $0.allSatisfy(\.cancelled) })
    }

    @Test func aShutdownWhileTheListenerIsStuckEndsTheRun() async throws {
        let attempts = Attempts(realFrom: .max)
        var configuration = BelfryServer.Configuration(info: ServerInfo(name: "mini", serverVersion: "test", keyHash: "00"))
        configuration.makeListener = { try attempts.make(host: $0, port: $1, tls: $2) }
        // The deadline never passes: only the shutdown can end the attempt.
        configuration.readyDeadline = { _ in await waitForCancellation() }
        let api = BelfryServer(configuration: configuration, provider: EchoProvider(), devices: InMemoryPairedDeviceStore())
        let stop = OnceSignal()
        let run = Task {
            try await api.run(onListening: { _ in Issue.record("nothing listens") }, until: { await stop.wait() })
        }
        await attempts.madeOne.wait()
        await attempts.stuck.withLock { $0[0] }.listening.wait()
        stop.fire()
        try await run.value
        #expect(attempts.made.withLock { $0 } == 1)
    }
}
#endif
