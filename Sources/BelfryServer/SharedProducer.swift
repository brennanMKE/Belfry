// SharedProducer.swift

import BelfryProtocol
import Foundation

/// One source's sampler, shared by every subscriber to it. It samples when the earliest live
/// subscriber is due, so it runs at the shortest live interval, and sends the sample to each
/// subscriber that is due, so none gets snapshots faster than its own interval. With every
/// subscriber paused it parks and samples nothing.
///
/// With `updates` it samples nothing: it reads that stream and sends each subscriber the newest
/// snapshot it hasn't had, once its interval allows.
///
/// With `changes` it reads a snapshot for a subscriber when that one is due and something changed
/// since its last read, or its refresh is due.
///
/// With `nudges` it still samples at each interval, and a nudge also makes every live subscriber
/// due once `nudgeDelay` has passed, so a burst of them costs one sample.
actor SharedProducer {
    struct Subscriber {
        var interval: Duration
        var due: Duration
        var lastSent: Duration?
        var paused = false
        /// `updates` only: the newest version this subscriber was sent.
        var sentVersion = 0
        /// `changes` only: the next read must send, and when the last snapshot or refresh was.
        var fresh = true
        var refreshed: Duration = .zero
        let deliver: @Sendable (Data) async -> Void
        let end: @Sendable (DataEnded) async -> Void
    }

    private let clock: any DataClock
    private let minimumInterval: Duration
    private let sample: @Sendable () async throws -> Data
    private let updates: (@Sendable () -> AsyncThrowingStream<Data, any Error>)?
    private let changes: DataChangesPlan?
    private let nudges: (@Sendable () -> AsyncStream<Void>)?
    static let nudgeDelay = Duration.seconds(1)
    private var feed: Task<Void, Never>?
    private var latest: Data?
    private var version = 0
    private var subscribers: [UUID: Subscriber] = [:]
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    private var parked: CheckedContinuation<Void, Never>?
    private(set) var stopped = false

    init(clock: any DataClock, minimumInterval: Duration, sample: @escaping @Sendable () async throws -> Data,
         updates: (@Sendable () -> AsyncThrowingStream<Data, any Error>)? = nil, changes: DataChangesPlan? = nil,
         nudges: (@Sendable () -> AsyncStream<Void>)? = nil) {
        self.clock = clock
        self.minimumInterval = minimumInterval
        self.sample = sample
        self.updates = updates
        self.changes = changes
        self.nudges = nudges
    }

    /// False once the producer has stopped (its last subscriber left, or it failed); the hub
    /// then makes a new one.
    func add(_ id: UUID, interval: Duration, deliver: @escaping @Sendable (Data) async -> Void,
             end: @escaping @Sendable (DataEnded) async -> Void) -> Bool {
        guard !stopped else { return false }
        subscribers[id] = Subscriber(interval: max(interval, minimumInterval), due: .zero, deliver: deliver, end: end)
        if loop == nil {
            loop = Task { await run() }
            if let updates { feed = Task { await consume(updates) } }
            if let changes { feed = Task { await watch(changes) } }
            if let nudges { feed = Task { await follow(nudges()) } }
        }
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
        if !paused {
            subscriber.due = subscriber.lastSent.map { $0 + minimumInterval } ?? .zero
            subscriber.sentVersion = 0
            subscriber.fresh = true
        }
        subscribers[id] = subscriber
        wake()
    }

    func stop() {
        stopped = true
        subscribers.removeAll()
        loop?.cancel()
        feed?.cancel()
        wake()
    }

    private func consume(_ updates: @Sendable () -> AsyncThrowingStream<Data, any Error>) async {
        let ended: DataEnded
        do {
            for try await data in updates() {
                guard !stopped else { return }
                latest = data
                version += 1
                wake()
            }
            ended = DataEnded(reason: .failed)
        } catch {
            ended = error as? DataEnded ?? DataEnded(reason: .failed)
        }
        await fail(ended)
    }

    private func watch(_ plan: DataChangesPlan) async {
        for await _ in await plan.changes() {
            guard !stopped else { return }
            version += 1
            wake()
        }
        await fail(DataEnded(reason: .failed))
    }

    /// The stream ending leaves the subscribers on their intervals. A nudge during the delay is
    /// covered by the sample that follows it or, when buffered, by one more.
    private func follow(_ nudges: AsyncStream<Void>) async {
        for await _ in nudges {
            guard (try? await clock.sleep(until: clock.now + Self.nudgeDelay)) != nil, !stopped else { return }
            let now = clock.now
            for (id, subscriber) in subscribers {
                subscribers[id]?.due = min(subscriber.due, max(now, subscriber.lastSent.map { $0 + minimumInterval } ?? now))
            }
            wake()
        }
    }

    private func fail(_ ended: DataEnded) async {
        guard !stopped else { return }
        let ending = Array(subscribers.values)
        stop()
        for subscriber in ending { await subscriber.end(ended) }
    }

    private func wake() {
        sleeper?.cancel()
        parked?.resume()
        parked = nil
    }

    private func run() async {
        while !stopped, !Task.isCancelled {
            if updates != nil {
                await push()
                continue
            }
            if let changes {
                await pull(changes)
                continue
            }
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
                await fail(error as? DataEnded ?? DataEnded(reason: .failed))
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

    /// One step of the push loop: park until a subscriber lacks the newest snapshot, wait until
    /// it is due, then send it to every subscriber that lacks it and is due.
    private func push() async {
        let version = self.version
        guard let data = latest,
              let due = subscribers.values.filter({ !$0.paused && $0.sentVersion < version }).map(\.due).min() else {
            await withCheckedContinuation { parked = $0 }
            return
        }
        let now = clock.now
        if due > now {
            let clock = self.clock
            let sleep = Task { _ = try? await clock.sleep(until: due) }
            sleeper = sleep
            await sleep.value
            sleeper = nil
            return
        }
        for id in Array(subscribers.keys) {
            guard !stopped, let subscriber = subscribers[id], !subscriber.paused, subscriber.sentVersion < version,
                  subscriber.due <= now else { continue }
            var sent = subscriber
            sent.lastSent = now
            sent.due = now + subscriber.interval
            sent.sentVersion = version
            subscribers[id] = sent
            await subscriber.deliver(data)
        }
    }

    /// One step of the `changes` loop: park until a subscriber has something to read for, wait
    /// until it is due, then read for it.
    private func pull(_ plan: DataChangesPlan) async {
        var next: (id: UUID, at: Duration, reason: DataReadReason)?
        for (id, subscriber) in subscribers where !subscriber.paused {
            let at: Duration, reason: DataReadReason
            if subscriber.fresh || subscriber.sentVersion < version {
                (at, reason) = (subscriber.due, subscriber.fresh ? .fresh : .changed)
            } else if let refresh = plan.refreshInterval {
                (at, reason) = (max(subscriber.due, subscriber.refreshed + refresh), .refresh)
            } else {
                continue
            }
            if next.map({ at < $0.at }) ?? true { next = (id, at, reason) }
        }
        guard let next else {
            await withCheckedContinuation { parked = $0 }
            return
        }
        let now = clock.now
        if next.at > now {
            let clock = self.clock
            let sleep = Task { _ = try? await clock.sleep(until: next.at) }
            sleeper = sleep
            await sleep.value
            sleeper = nil
            return
        }
        // Marked before the read: a change or a resume during it asks for another.
        subscribers[next.id]?.sentVersion = version
        subscribers[next.id]?.fresh = false
        if next.reason != .changed { subscribers[next.id]?.refreshed = now }
        let data: Data?
        do {
            data = try await plan.read(next.reason)
        } catch {
            await fail(error as? DataEnded ?? DataEnded(reason: .failed))
            return
        }
        guard !stopped, let data, var subscriber = subscribers[next.id] else { return }
        subscriber.lastSent = now
        subscriber.due = now + subscriber.interval
        subscriber.refreshed = now
        subscribers[next.id] = subscriber
        await subscriber.deliver(data)
    }
}
