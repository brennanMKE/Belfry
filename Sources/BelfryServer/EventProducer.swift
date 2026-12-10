// EventProducer.swift

import BelfryProtocol
import Foundation

/// One events source (a `log stream` process), shared by every subscriber to it, paced per
/// subscriber as `DataEventsPlan` describes. The source starts with the first subscriber, whose
/// `add` returns once it has (or throws its refusal), and is cancelled when the last one leaves.
actor EventProducer {
    struct Subscriber {
        var queue: [Data] = []
        var dropped: UInt64 = 0
        var paused = false
        var due: Duration = .zero
        let deliver: @Sendable (DataEvents) async -> Void
        let end: @Sendable (DataEnded) async -> Void

        /// Not paused, with records or a count to send.
        var isWaiting: Bool { !paused && (!queue.isEmpty || dropped > 0) }

        mutating func drop(_ count: UInt64) {
            dropped = DataEvents.sum(dropped, count)
        }

        /// The oldest records that fit in one batch, and the count of those dropped before them.
        mutating func takeBatch(maxRecords: Int, maxBytes: Int) -> DataEvents {
            var count = 0
            var bytes = 0
            while count < queue.count, count < maxRecords,
                  DataEvents.batchBytes(count: count + 1, bytes: bytes + queue[count].count) <= maxBytes {
                bytes += queue[count].count
                count += 1
            }
            let batch = DataEvents(records: Array(queue.prefix(count)), dropped: dropped)
            queue.removeFirst(count)
            dropped = 0
            return batch
        }
    }

    private enum Phase {
        case starting, ready, stopped
    }

    private let clock: any DataClock
    private let plan: DataEventsPlan
    private let maxBatchBytes: Int
    private var phase = Phase.starting
    private var subscribers: [UUID: Subscriber] = [:]
    private var readyWaiters: [CheckedContinuation<DataError?, Never>] = []
    private var failure: DataError?
    private var feed: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var parked: CheckedContinuation<Void, Never>?
    /// Records (sent or dropped) taken from the source so far, and who waits for a count; for tests.
    private var received = 0
    private var receivedWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    /// `maxMessageBytes` bounds a batch as well as the plan's own limit.
    init(clock: any DataClock, plan: DataEventsPlan, maxMessageBytes: Int) {
        self.clock = clock
        self.plan = plan
        // type, channel and seq: 13 bytes.
        maxBatchBytes = max(DataEvents.batchOverhead + 1, min(plan.maxBatchBytes, maxMessageBytes - 13))
    }

    var stopped: Bool { phase == .stopped }

    /// The largest record a batch can carry; larger ones are dropped and counted.
    private var maxRecordBytes: Int { maxBatchBytes - DataEvents.batchOverhead }

    /// Adds a subscriber once the source has started. False once the producer has stopped (the
    /// hub then makes a new one); throws when the source failed to start.
    func add(_ id: UUID, deliver: @escaping @Sendable (DataEvents) async -> Void,
             end: @escaping @Sendable (DataEnded) async -> Void) async throws(DataError) -> Bool {
        guard phase != .stopped else { return false }
        subscribers[id] = Subscriber(deliver: deliver, end: end)
        if feed == nil { start() }
        if phase == .starting, let error = await withCheckedContinuation({ readyWaiters.append($0) }) {
            subscribers[id] = nil
            throw error
        }
        wake()
        return true
    }

    /// Removes a subscriber; returns true when the producer has stopped, so the hub can forget it.
    func remove(_ id: UUID) -> Bool {
        subscribers[id] = nil
        if phase != .stopped, subscribers.isEmpty { stop() }
        return phase == .stopped
    }

    /// Pausing drops and counts what the subscriber had queued and everything until it resumes.
    func setPaused(_ id: UUID, _ paused: Bool) {
        guard var subscriber = subscribers[id], subscriber.paused != paused else { return }
        subscriber.paused = paused
        if paused {
            subscriber.drop(UInt64(subscriber.queue.count))
            subscriber.queue.removeAll()
        }
        subscribers[id] = subscriber
        wake()
    }

    func stop() {
        guard phase != .stopped else { return }
        phase = .stopped
        subscribers.removeAll()
        feed?.cancel()
        timeout?.cancel()
        loop?.cancel()
        let waiters = readyWaiters
        readyWaiters.removeAll()
        let error = failure ?? DataError(code: .failed, message: "the stream stopped before it started")
        for waiter in waiters { waiter.resume(returning: error) }
        for waiter in receivedWaiters { waiter.continuation.resume() }
        receivedWaiters.removeAll()
        wake()
    }

    /// Returns once `count` records have come from the source, or the producer has stopped.
    func waitUntilReceived(_ count: Int) async {
        guard received < count, phase != .stopped else { return }
        await withCheckedContinuation { receivedWaiters.append((count, $0)) }
    }

    private func start() {
        let events = plan.events
        feed = Task { await self.consume(events) }
        loop = Task { await self.run() }
        let clock = self.clock
        let deadline = clock.now + plan.readyTimeout
        timeout = Task {
            do { try await clock.sleep(until: deadline) } catch { return }
            await self.timedOut()
        }
    }

    private func timedOut() async {
        guard phase == .starting else { return }
        await fail(DataError(code: .timedOut, message: "the stream didn't start in time"))
    }

    private func consume(_ events: @Sendable () -> AsyncThrowingStream<DataEvents, any Error>) async {
        do {
            for try await batch in events() {
                guard phase != .stopped else { return }
                if phase == .starting { becomeReady() }
                take(batch)
            }
            await fail(DataEnded(reason: .failed, message: "the stream ended"))
        } catch {
            await fail(error)
        }
    }

    private func becomeReady() {
        phase = .ready
        timeout?.cancel()
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    /// Before the start, refuses the waiting opens; after it, ends every subscriber.
    private func fail(_ error: any Error) async {
        switch phase {
        case .stopped:
            return
        case .starting:
            failure = switch error {
            case let error as DataError: error
            case let ended as DataEnded: DataError(code: .failed, message: ended.message)
            default: DataError(code: .failed)
            }
            stop()
        case .ready:
            let ending = Array(subscribers.values)
            stop()
            let ended = error as? DataEnded ?? DataEnded(reason: .failed, message: (error as? DataError)?.message)
            for subscriber in ending { await subscriber.end(ended) }
        }
    }

    private func take(_ batch: DataEvents) {
        let fitting = batch.records.filter { $0.count <= maxRecordBytes }
        let oversized = UInt64(batch.records.count - fitting.count)
        for id in Array(subscribers.keys) {
            guard var subscriber = subscribers[id] else { continue }
            subscriber.drop(DataEvents.sum(batch.dropped, oversized))
            if subscriber.paused {
                subscriber.drop(UInt64(fitting.count))
            } else {
                subscriber.queue.append(contentsOf: fitting)
                let excess = subscriber.queue.count - plan.maxQueuedRecords
                if excess > 0 {
                    subscriber.queue.removeFirst(excess)
                    subscriber.drop(UInt64(excess))
                }
            }
            subscribers[id] = subscriber
        }
        received += batch.records.count + Int(clamping: batch.dropped)
        receivedWaiters.removeAll { waiter in
            guard waiter.count <= received else { return false }
            waiter.continuation.resume()
            return true
        }
        wake()
    }

    private func wake() {
        sleeper?.cancel()
        parked?.resume()
        parked = nil
    }

    private func run() async {
        while phase != .stopped, !Task.isCancelled {
            guard phase == .ready, let due = subscribers.values.filter(\.isWaiting).map(\.due).min() else {
                await withCheckedContinuation { parked = $0 }
                continue
            }
            let now = clock.now
            if due > now {
                let clock = self.clock
                let sleep = Task { _ = try? await clock.sleep(until: due) }
                sleeper = sleep
                await sleep.value
                sleeper = nil
                continue
            }
            for id in Array(subscribers.keys) {
                // Delivery suspends, so one may have left, paused or the producer stopped meanwhile.
                guard phase != .stopped, var subscriber = subscribers[id], subscriber.isWaiting, subscriber.due <= now else { continue }
                let batch = subscriber.takeBatch(maxRecords: plan.maxRecordsPerBatch, maxBytes: maxBatchBytes)
                subscriber.due = now + plan.batchInterval
                subscribers[id] = subscriber
                await subscriber.deliver(batch)
            }
        }
    }
}
