// SharedProducer.swift

import BelfryProtocol
import Foundation

/// One source's sampler, shared by every subscriber to it. It samples when the earliest live
/// subscriber is due, so it runs at the shortest live interval, and sends the sample to each
/// subscriber that is due, so none gets snapshots faster than its own interval. With every
/// subscriber paused it parks and samples nothing.
actor SharedProducer {
    struct Subscriber {
        var interval: Duration
        var due: Duration
        var lastSent: Duration?
        var paused = false
        let deliver: @Sendable (Data) async -> Void
        let end: @Sendable (DataEnded) async -> Void
    }

    private let clock: any DataClock
    private let minimumInterval: Duration
    private let sample: @Sendable () async throws -> Data
    private var subscribers: [UUID: Subscriber] = [:]
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var parked: CheckedContinuation<Void, Never>?
    private(set) var stopped = false

    init(clock: any DataClock, minimumInterval: Duration, sample: @escaping @Sendable () async throws -> Data) {
        self.clock = clock
        self.minimumInterval = minimumInterval
        self.sample = sample
    }

    /// False once the producer has stopped (its last subscriber left, or it failed); the hub
    /// then makes a new one.
    func add(_ id: UUID, interval: Duration, deliver: @escaping @Sendable (Data) async -> Void,
             end: @escaping @Sendable (DataEnded) async -> Void) -> Bool {
        guard !stopped else { return false }
        subscribers[id] = Subscriber(interval: max(interval, minimumInterval), due: .zero, deliver: deliver, end: end)
        if loop == nil { loop = Task { await run() } }
        wake()
        return true
    }

    /// Removes a subscriber; returns true when the producer has stopped (now, or earlier after
    /// a failure), so the hub can forget it.
    func remove(_ id: UUID) -> Bool {
        subscribers[id] = nil
        if !stopped, subscribers.isEmpty { stop() }
        return stopped
    }

    func setPaused(_ id: UUID, _ paused: Bool) {
        guard var subscriber = subscribers[id], subscriber.paused != paused else { return }
        subscriber.paused = paused
        // Resuming sends one fresh snapshot, as soon as the minimum interval allows.
        if !paused { subscriber.due = subscriber.lastSent.map { $0 + minimumInterval } ?? .zero }
        subscribers[id] = subscriber
        wake()
    }

    func stop() {
        stopped = true
        subscribers.removeAll()
        loop?.cancel()
        wake()
    }

    private func wake() {
        sleeper?.cancel()
        parked?.resume()
        parked = nil
    }

    private func run() async {
        while !stopped, !Task.isCancelled {
            guard let due = subscribers.values.filter({ !$0.paused }).map(\.due).min() else {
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
            let data: Data
            do {
                data = try await sample()
            } catch {
                let ended = error as? DataEnded ?? DataEnded(reason: .failed)
                let ending = Array(subscribers.values)
                stop()
                for subscriber in ending { await subscriber.end(ended) }
                return
            }
            for id in Array(subscribers.keys) {
                // Delivery suspends, so one may have left, paused or the producer stopped meanwhile.
                guard !stopped, let subscriber = subscribers[id], !subscriber.paused, subscriber.due <= now else { continue }
                var sent = subscriber
                sent.lastSent = now
                sent.due = now + subscriber.interval
                subscribers[id] = sent
                await subscriber.deliver(data)
            }
        }
    }
}
