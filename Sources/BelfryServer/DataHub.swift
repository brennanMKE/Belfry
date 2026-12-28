// DataHub.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// Sends a data connection's frames and closes it; a WebSocket on `/v1/connect`, or an
/// in-process pipe in tests.
public protocol DataTransport: Sendable {
    func send(_ data: Data) async throws
    /// Closes with a WebSocket close code (1000, 1002, 1008, 1013); does nothing once closing.
    func close(code: UInt16, reason: String) async
}

/// The data services of one server process and every data connection to them: the services by
/// name and major version, the per-device limits (`DataLimits`), and one `SharedProducer` per
/// source. `epoch` is made once per process, so a hand-off or restart starts a new one.
///
/// Only paired devices over the pinned mutual-TLS listener reach it (`/v1/connect`); the local
/// agent socket never offers it.
public actor DataHub {
    public struct Subscription: Hashable, Sendable {
        let key: String
        let id: UUID
        var events = false
        /// What `admit` counted, given back by `detach`.
        var slot: Slot?
    }

    /// One subscription counted against its service's `maxSubscriptionsPerDevice` and
    /// `maxSources`.
    public struct Slot: Hashable, Sendable {
        let service: String
        let source: String
        let pin: KeyPin
    }

    public nonisolated let epoch: String
    public nonisolated let limits: DataLimits
    public nonisolated let clock: any DataClock
    public nonisolated let services: [any DataService]
    /// Each device's open connections, oldest first.
    private var connections: [KeyPin: [ObjectIdentifier]] = [:]
    private var buckets: [KeyPin: TokenBucket] = [:]
    private var producers: [String: SharedProducer] = [:]
    private var eventProducers: [String: EventProducer] = [:]
    /// Per service: each device's counted subscriptions, and each source's.
    private var deviceSlots: [String: [KeyPin: Int]] = [:]
    private var sourceSlots: [String: [String: Int]] = [:]
    private var sessions: [ObjectIdentifier: DataSession] = [:]
    private var handingOff = false

    /// At most one service per name and major version.
    public init(services: [any DataService] = [], limits: DataLimits = .standard,
                clock: any DataClock = ContinuousDataClock(), epoch: String = DataHello.makeEpoch()) {
        precondition(Set(services.map { "\($0.name)/\($0.version)" }).count == services.count, "a data service is registered twice")
        self.services = services
        self.limits = limits
        self.clock = clock
        self.epoch = epoch
    }

    /// Every service as `ServerInfo.capabilities` lists it, each followed by its `features`.
    public nonisolated var capabilities: [String] { services.flatMap { [$0.capability.description] + $0.features } }

    /// What `hello` tells `caller`: the services it is offered.
    public nonisolated func capabilities(for caller: Caller) -> [String] {
        services.filter { $0.isOffered(to: caller) }.map(\.capability.description)
    }

    nonisolated func service(_ name: String, version: Int) throws(DataError) -> any DataService {
        let named = services.filter { $0.name == name }
        guard !named.isEmpty else { throw DataError(code: .unknownService) }
        guard let service = named.first(where: { $0.version == version }) else {
            throw DataError(code: .unsupportedVersion, message: "versions offered: \(named.map { String($0.version) }.joined(separator: ", "))")
        }
        return service
    }

    /// Open data connections.
    public var connectionCount: Int { sessions.count }

    /// Each device's open data connections, oldest first, for the status report.
    public func connectionStatus() async -> [KeyPin: [BelfryStatusReport.DataConnection]] {
        var status: [KeyPin: [BelfryStatusReport.DataConnection]] = [:]
        for session in Array(sessions.values) {
            status[session.pin, default: []].append(await session.status())
        }
        return status.mapValues { $0.sorted { $0.connectedAt < $1.connectedAt } }
    }

    /// Serves one data connection until either side closes it. The caller is the paired device
    /// with `pin`; anyone else is closed with 1008. Past `connectionsPerDevice` the device's oldest
    /// connection is closed with 1013 (`BelfryCloseReason.replacedByNewerConnection`) and this one
    /// served; during a hand-off this one is refused with 1013. With `liveStreams`, unpairing the device closes it (1008), and a
    /// permissions change that takes a permission away or changes the capabilities it is offered
    /// closes it with `BelfryCloseCode.permissionsChanged` (4001).
    public nonisolated func serve<Inbound: AsyncSequence & Sendable>(
        transport: any DataTransport, inbound: Inbound, pin: KeyPin?, devices: any PairedDeviceStore,
        liveStreams: LiveStreams? = nil
    ) async where Inbound.Element == Data, Inbound.Failure == Never {
        let ticket = liveStreams?.ticket(pin, kind: .data)
        let caller: Caller
        do {
            caller = try Caller.resolve(pin, in: devices)
        } catch {
            let message = BelfryServer.message(for: error)
            Self.logger.notice("\(LogText.refused(1008, "data: " + message), privacy: .public)")
            await transport.close(code: 1008, reason: BelfryServer.closeReason(message))
            return
        }
        let session = DataSession(hub: self, transport: transport, pin: caller.device.pin, devices: devices)
        switch await admit(session, caller.device.pin) {
        case .refused(let code, let reason):
            Self.logger.notice("\(LogText.refused(Int(code), "data: " + reason), privacy: .public) \(LogText.pin(caller.device.pin.hex), privacy: .public)")
            await transport.close(code: code, reason: reason)
            return
        case .admitted(let displaced):
            if !displaced.isEmpty {
                Self.logger.notice("data: \(displaced.count, privacy: .public) older connections replaced \(LogText.pin(caller.device.pin.hex), privacy: .public)")
            }
            // Not awaited: closing a connection the network cut can wait on its socket.
            for old in displaced {
                Task { await old.finish(code: UInt16(BelfryCloseCode.tryAgainLater), reason: BelfryCloseReason.replacedByNewerConnection) }
            }
        }
        var registration: LiveStreams.Registration?
        if let liveStreams, let ticket {
            switch liveStreams.register(ticket, drop: { drop in
                Task { await session.finish(code: UInt16(drop.code), reason: BelfryServer.closeReason(drop.reason)) }
            }) {
            case .registered(let registered): registration = registered
            case .dropped(let drop):
                Self.logger.notice("\(LogText.refused(drop.code, "data: " + drop.reason), privacy: .public)")
                await transport.close(code: UInt16(drop.code), reason: BelfryServer.closeReason(drop.reason))
                await release(session, caller.device.pin)
                return
            }
        }
        let hello = DataHello(epoch: epoch, capabilities: capabilities(for: caller), limits: limits)
        await session.run(inbound: inbound, hello: hello)
        registration.map { liveStreams?.unregister($0) }
        await release(session, caller.device.pin)
    }

    /// Before a hand-off: closes every data connection with 1013 (clients subscribe again to
    /// the new image), refuses new ones, stops every producer and has every service stop what
    /// it runs, so no child process outlives the exec unreaped.
    public func handOff() async {
        handingOff = true
        let open = Array(sessions.values)
        Self.logger.notice("data: hand-off closes \(open.count, privacy: .public) connections")
        for session in open { await session.finish(code: 1013, reason: BelfryCloseReason.serverRestarting) }
        for producer in producers.values { await producer.stop() }
        producers.removeAll()
        for producer in eventProducers.values { await producer.stop() }
        eventProducers.removeAll()
        for service in services { await service.stop() }
    }

    /// After a hand-off that didn't happen.
    public func cancelHandOff() {
        handingOff = false
    }

    // MARK: - Connections

    private enum Admission {
        case refused(UInt16, String)
        /// The device's oldest connections, no longer counted, for the caller to close.
        case admitted(displacing: [DataSession])
    }

    /// Never refuses for the device's count: a connection the network cut keeps counting until
    /// the keepalive ends it, so a device reconnecting twice within that time would otherwise be
    /// shut out (issue 0199).
    private func admit(_ session: DataSession, _ pin: KeyPin) -> Admission {
        if handingOff { return .refused(UInt16(BelfryCloseCode.tryAgainLater), BelfryCloseReason.serverRestarting) }
        var open = connections[pin, default: []]
        var displaced: [DataSession] = []
        while !open.isEmpty, open.count >= max(1, limits.connectionsPerDevice) {
            if let old = sessions.removeValue(forKey: open.removeFirst()) { displaced.append(old) }
        }
        let id = ObjectIdentifier(session)
        open.append(id)
        connections[pin] = open
        sessions[id] = session
        return .admitted(displacing: displaced)
    }

    private func release(_ session: DataSession, _ pin: KeyPin) {
        let id = ObjectIdentifier(session)
        guard sessions.removeValue(forKey: id) != nil else { return }
        let open = connections[pin, default: []].filter { $0 != id }
        connections[pin] = open.isEmpty ? nil : open
        if open.isEmpty, let bucket = buckets[pin], bucketIsFull(bucket) { buckets[pin] = nil }
    }

    // MARK: - Operations

    /// Spends one open or request from `pin`'s bucket; returns the seconds until one is
    /// available when it is empty. `pause`, `resume` and `close` never come here.
    func spendOperation(_ pin: KeyPin) -> Int? {
        let time = date()
        var bucket = buckets[pin] ?? TokenBucket(rate: operationRate, at: time)
        bucket.refill(at: time)
        defer { buckets[pin] = bucket }
        guard bucket.tokens >= 1 - TokenBucket.epsilon else {
            return max(1, TokenBucket.wholeSeconds(bucket.secondsUntil(1)))
        }
        bucket.tokens -= 1
        return nil
    }

    private var operationRate: TerminalLimits.Rate {
        TerminalLimits.Rate(perMinute: limits.operationsPerMinute, burst: limits.operationsBurst)
    }

    private func date() -> Date {
        let (seconds, attoseconds) = clock.now.components
        return Date(timeIntervalSinceReferenceDate: Double(seconds) + Double(attoseconds) / 1e18)
    }

    private func bucketIsFull(_ bucket: TokenBucket) -> Bool {
        var bucket = bucket
        bucket.refill(at: date())
        return bucket.isFull
    }

    // MARK: - Slots

    /// Counts a subscription to `plan`'s source against the service's per-device and per-server
    /// limits, or refuses it `limit`. Nil for a service with neither limit.
    func admit(_ service: any DataService, _ plan: DataSubscriptionPlan, _ pin: KeyPin) throws(DataError) -> Slot? {
        guard service.maxSubscriptionsPerDevice != nil || service.maxSources != nil else { return nil }
        let name = "\(service.name)/\(service.version)"
        let devices = deviceSlots[name, default: [:]]
        let sources = sourceSlots[name, default: [:]]
        if let most = service.maxSubscriptionsPerDevice, devices[pin, default: 0] >= most {
            throw DataError(code: .limit, message: "at most \(most) \(name) subscriptions per device; close one first", reason: DataErrorReason.perDevice)
        }
        if let most = service.maxSources, sources[plan.source] == nil, sources.count >= most {
            throw DataError(code: .limit, message: "the server runs at most \(most) distinct \(name) streams at once; subscribe to one already running or wait for one to close", reason: DataErrorReason.perHost)
        }
        deviceSlots[name, default: [:]][pin, default: 0] += 1
        sourceSlots[name, default: [:]][plan.source, default: 0] += 1
        return Slot(service: name, source: plan.source, pin: pin)
    }

    func release(_ slot: Slot?) {
        guard let slot else { return }
        let devices = deviceSlots[slot.service, default: [:]][slot.pin, default: 1] - 1
        deviceSlots[slot.service]?[slot.pin] = devices > 0 ? devices : nil
        let sources = sourceSlots[slot.service, default: [:]][slot.source, default: 1] - 1
        sourceSlots[slot.service]?[slot.source] = sources > 0 ? sources : nil
    }

    // MARK: - Producers

    private func key(_ service: any DataService, _ plan: DataSubscriptionPlan) -> String {
        "\(service.name)/\(service.version)\n\(plan.source)"
    }

    /// Adds a subscriber to the producer for `plan`'s source, making one when there is none.
    func attach(_ service: any DataService, _ plan: DataSubscriptionPlan, slot: Slot? = nil,
                deliver: @escaping @Sendable (Data) async -> Void,
                end: @escaping @Sendable (DataEnded) async -> Void) async -> Subscription {
        let key = key(service, plan)
        let id = UUID()
        while true {
            let producer = producers[key] ?? SharedProducer(clock: clock, minimumInterval: .seconds(limits.minimumSnapshotIntervalSeconds),
                                                            sample: plan.sample, updates: plan.updates, changes: plan.changes,
                                                            nudges: plan.nudges)
            producers[key] = producer
            if await producer.add(id, interval: plan.interval, deliver: deliver, end: end) { break }
            if producers[key] === producer { producers[key] = nil }
        }
        return Subscription(key: key, id: id, slot: slot)
    }

    /// Adds a subscriber to the events producer for `plan`'s source, starting one when there is
    /// none, once the source has started. Throws the source's refusal. `slot` stays the caller's
    /// to release when this throws.
    func attachEvents(_ service: any DataService, _ plan: DataSubscriptionPlan, _ events: DataEventsPlan, slot: Slot?,
                      deliver: @escaping @Sendable (DataEvents) async -> Void,
                      end: @escaping @Sendable (DataEnded) async -> Void) async throws(DataError) -> Subscription {
        let key = key(service, plan)
        let id = UUID()
        while true {
            if handingOff { throw DataError(code: .failed, message: "server restarting") }
            let producer = eventProducers[key] ?? EventProducer(clock: clock, plan: events, maxMessageBytes: limits.maxMessageBytes)
            eventProducers[key] = producer
            let added: Bool
            do throws(DataError) {
                added = try await producer.add(id, deliver: deliver, end: end)
            } catch {
                if eventProducers[key] === producer { eventProducers[key] = nil }
                throw error
            }
            if added { break }
            if eventProducers[key] === producer { eventProducers[key] = nil }
        }
        return Subscription(key: key, id: id, events: true, slot: slot)
    }

    func detach(_ subscription: Subscription) async {
        release(subscription.slot)
        if subscription.events {
            guard let producer = eventProducers[subscription.key] else { return }
            if await producer.remove(subscription.id), eventProducers[subscription.key] === producer {
                eventProducers[subscription.key] = nil
            }
            return
        }
        guard let producer = producers[subscription.key] else { return }
        if await producer.remove(subscription.id), producers[subscription.key] === producer {
            producers[subscription.key] = nil
        }
    }

    func setPaused(_ subscription: Subscription, _ paused: Bool) async {
        if subscription.events {
            await eventProducers[subscription.key]?.setPaused(subscription.id, paused)
        } else {
            await producers[subscription.key]?.setPaused(subscription.id, paused)
        }
    }

    /// Live producers, one per source, snapshot and events alike.
    public var producerCount: Int { producers.count + eventProducers.count }

    /// Returns once the events source `source` of `service` (`logs/1`) has taken `count` records,
    /// for tests.
    func waitForEvents(_ count: Int, service: String, source: String) async {
        await eventProducers["\(service)\n\(source)"]?.waitUntilReceived(count)
    }

    /// Subscriptions counted against a service's limits, for tests.
    func slotCount(_ service: String) -> (devices: Int, sources: Int) {
        (deviceSlots[service, default: [:]].values.reduce(0, +), sourceSlots[service, default: [:]].count)
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}
