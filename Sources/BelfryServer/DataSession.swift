// DataSession.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import os

/// One data connection: its channels, and what waits to be sent. Control frames (`hello`,
/// `opened`, `refused`, `ended`, `response`) go out in order, before snapshots; each channel holds
/// at most one unsent snapshot, newest wins, and a paused channel holds none.
///
/// Requests run beside the frame loop, at most `maxRequestsInFlight` at once, so a slow one
/// never holds up the connection's other frames. Each response goes out when it is ready;
/// closing or ending its channel, or the connection, cancels it and nothing is sent for it.
actor DataSession {
    static let maxRequestsInFlight = 8

    private struct InFlight {
        let channel: UInt32
        let task: Task<Void, Never>
    }

    private struct Channel {
        var open: DataOpen
        var service: any DataService
        var generation: UInt64
        var subscription: DataHub.Subscription?
        var paused = false
        var seq: UInt64 = 0
        var bytes = 0
        let openedAt: Duration
    }

    private let hub: DataHub
    private let transport: any DataTransport
    let pin: KeyPin
    private let connectedAt = Date()
    private let devices: any PairedDeviceStore
    private var limits: DataLimits { hub.limits }
    private var channels: [UInt32: Channel] = [:]
    private var generation: UInt64 = 0
    private var control: [DataFrame] = []
    private var pending: [UInt32: Data] = [:]
    private var pendingOrder: [UInt32] = []
    private var writerWaiter: CheckedContinuation<DataFrame?, Never>?
    private var finished = false
    private var bytesSent = 0
    private var requests: [UInt64: InFlight] = [:]
    private var requestCount: UInt64 = 0

    init(hub: DataHub, transport: any DataTransport, pin: KeyPin, devices: any PairedDeviceStore) {
        self.hub = hub
        self.transport = transport
        self.pin = pin
        self.devices = devices
    }

    private var logger: Logger { DataHub.logger }
    private var pinText: String { LogText.pin(pin.hex) }

    func run<Inbound: AsyncSequence & Sendable>(inbound: Inbound, hello: DataHello) async
    where Inbound.Element == Data, Inbound.Failure == Never {
        let started = hub.clock.now
        logger.notice("data: connected \(self.pinText, privacy: .public)")
        enqueue(.hello(hello))
        let writer = Task { await self.write() }
        for await data in inbound {
            await receive(data)
            if finished { break }
        }
        await finish(code: 1000, reason: "")
        await writer.value
        let seconds = (hub.clock.now - started).components.seconds
        logger.notice("data: disconnected \(self.pinText, privacy: .public) after \(seconds, privacy: .public) s, \(self.bytesSent, privacy: .public) bytes sent")
    }

    /// Ends every subscription and closes the connection with `code`.
    func finish(code: UInt16, reason: String) async {
        guard !finished else { return }
        finished = true
        let subscriptions = channels.values.compactMap(\.subscription)
        channels.removeAll()
        for request in requests.values { request.task.cancel() }
        requests.removeAll()
        control.removeAll()
        pending.removeAll()
        pendingOrder.removeAll()
        writerWaiter?.resume(returning: nil)
        writerWaiter = nil
        for subscription in subscriptions { await hub.detach(subscription) }
        if code != 1000 {
            logger.notice("data: closed \(code, privacy: .public) \(self.pinText, privacy: .public): \(reason, privacy: .public)")
        }
        await transport.close(code: code, reason: reason)
    }

    // MARK: - Writing

    private func write() async {
        while let frame = await nextOutbound() {
            do {
                let data = try frame.encoded()
                try await transport.send(data)
                bytesSent += data.count
            } catch {
                await finish(code: 1011, reason: "send failed")
                return
            }
        }
    }

    private func nextOutbound() async -> DataFrame? {
        if let frame = takeOutbound() { return frame }
        if finished { return nil }
        return await withCheckedContinuation { writerWaiter = $0 }
    }

    private func takeOutbound() -> DataFrame? {
        if !control.isEmpty { return control.removeFirst() }
        while !pendingOrder.isEmpty {
            let channel = pendingOrder.removeFirst()
            guard let json = pending.removeValue(forKey: channel), var state = channels[channel] else { continue }
            state.seq += 1
            state.bytes += json.count
            channels[channel] = state
            return .snapshot(channel: channel, seq: state.seq, json: json)
        }
        return nil
    }

    private func enqueue(_ frame: DataFrame) {
        guard !finished else { return }
        control.append(frame)
        wakeWriter()
    }

    private func wakeWriter() {
        guard let waiter = writerWaiter, let frame = takeOutbound() else { return }
        writerWaiter = nil
        waiter.resume(returning: frame)
    }

    /// The channel is gone: its unsent snapshot is dropped and its requests are cancelled.
    private func dropChannel(_ channel: UInt32) {
        pending[channel] = nil
        pendingOrder.removeAll { $0 == channel }
        for (token, request) in requests where request.channel == channel {
            request.task.cancel()
            requests[token] = nil
        }
    }

    /// From the producer: the newest snapshot for `channel` replaces any unsent one.
    func offer(_ channel: UInt32, generation: UInt64, json: Data) async {
        guard let state = channels[channel], state.generation == generation, !state.paused else { return }
        // type, channel and seq: 13 bytes.
        guard json.count + 13 <= limits.maxMessageBytes else {
            await end(channel, DataEnded(reason: .failed, message: "the snapshot is larger than the message limit"))
            return
        }
        if pending.updateValue(json, forKey: channel) == nil { pendingOrder.append(channel) }
        wakeWriter()
    }

    /// From the producer, or here: the subscription on `channel` is over.
    func ended(_ channel: UInt32, generation: UInt64, _ ended: DataEnded) async {
        guard channels[channel]?.generation == generation else { return }
        await end(channel, ended)
    }

    private func end(_ channel: UInt32, _ ended: DataEnded) async {
        guard let state = channels.removeValue(forKey: channel) else { return }
        dropChannel(channel)
        enqueue(.ended(channel: channel, ended))
        logClosed(channel, state, why: "ended \(ended.reason)")
        if let subscription = state.subscription { await hub.detach(subscription) }
    }

    // MARK: - Reading

    func receive(_ data: Data) async {
        let frame: DataFrame
        do throws(DataFrame.DecodeError) {
            frame = try DataFrame(decoding: data)
        } catch {
            if case .unknownType = error { return }
            await finish(code: 1002, reason: "malformed frame")
            return
        }
        switch frame {
        case .open(let channel, let request): await open(channel, request)
        case .request(let channel, let id, let body): await request(channel, id, body)
        case .pause(let channel): await setPaused(channel, true)
        case .resume(let channel): await setPaused(channel, false)
        case .close(let channel):
            guard let state = channels.removeValue(forKey: channel) else { return }
            dropChannel(channel)
            logClosed(channel, state, why: "closed")
            if let subscription = state.subscription { await hub.detach(subscription) }
        case .hello, .opened, .refused, .ended, .response, .snapshot, .events:
            return
        }
    }

    /// The device as the store has it now, or nil after closing the connection (1008) when it
    /// is no longer paired.
    private func caller() async -> Caller? {
        do {
            return try Caller.resolve(pin, in: devices)
        } catch {
            await finish(code: 1008, reason: BelfryServer.message(for: error))
            return nil
        }
    }

    private func open(_ channel: UInt32, _ open: DataOpen) async {
        guard let caller = await caller() else { return }
        if let retry = await hub.spendOperation(pin) {
            return refuse(channel, nil, DataError(code: .limit, message: "too many opens and requests; try again in \(retry) s"))
        }
        guard channel != 0, channels[channel] == nil else {
            return refuse(channel, nil, DataError(code: .badChannel, message: channel == 0 ? "channel 0 is the connection" : "channel \(channel) is open"))
        }
        guard channels.count < limits.subscriptionsPerConnection else {
            return refuse(channel, nil, DataError(code: .limit, message: "at most \(limits.subscriptionsPerConnection) subscriptions per connection"))
        }
        let service: any DataService
        do throws(DataError) {
            service = try hub.service(open.service, version: open.version)
        } catch {
            return refuse(channel, nil, error)
        }
        guard service.isPermitted(caller, topic: open.topic) else {
            return refuse(channel, service, DataError(code: .notPermitted, message: "this device may not use \(service.capability)"))
        }
        generation += 1
        let generation = self.generation
        channels[channel] = Channel(open: open, service: service, generation: generation, openedAt: hub.clock.now)
        let plan: DataSubscriptionPlan
        do throws(DataError) {
            plan = try await service.subscribe(open, for: caller)
        } catch {
            guard channels[channel]?.generation == generation else { return }
            channels[channel] = nil
            return refuse(channel, service, error)
        }
        guard channels[channel]?.generation == generation else { return }
        enqueue(.opened(channel: channel, plan.opened))
        logger.notice("data: open \(service.capability, privacy: .public) channel \(channel, privacy: .public) \(self.pinText, privacy: .public)")
        guard !plan.requestsOnly else { return }
        let subscription = await hub.attach(service, plan,
                                            deliver: { [weak self] json in await self?.offer(channel, generation: generation, json: json) },
                                            end: { [weak self] ended in await self?.ended(channel, generation: generation, ended) })
        guard var state = channels[channel], state.generation == generation else {
            await hub.detach(subscription)
            return
        }
        state.subscription = subscription
        channels[channel] = state
        if state.paused { await hub.setPaused(subscription, true) }
    }

    private func refuse(_ channel: UInt32, _ service: (any DataService)?, _ error: DataError) {
        let name = service.map { "\($0.capability)" } ?? "-"
        logger.notice("data: refused \(error.code, privacy: .public) \(name, privacy: .public) channel \(channel, privacy: .public) \(self.pinText, privacy: .public)")
        enqueue(.refused(channel: channel, error))
    }

    /// Never counted against the operation budget and never refused for rate.
    private func setPaused(_ channel: UInt32, _ paused: Bool) async {
        guard var state = channels[channel], state.paused != paused else { return }
        state.paused = paused
        channels[channel] = state
        if paused {
            pending[channel] = nil
            pendingOrder.removeAll { $0 == channel }
        }
        if let subscription = state.subscription { await hub.setPaused(subscription, paused) }
    }

    /// Checks run here, in frame order; the service answers in a task of its own, to `completed`.
    private func request(_ channel: UInt32, _ id: UInt32, _ request: DataRequest) async {
        guard let caller = await caller() else { return }
        let started = hub.clock.now
        if let retry = await hub.spendOperation(pin) {
            return answer(channel, id, "-", started, .error(DataError(code: .limit, message: "too many opens and requests; try again in \(retry) s")))
        }
        guard let state = channels[channel] else {
            return answer(channel, id, "-", started, .error(DataError(code: .badChannel, message: "channel \(channel) has no subscription")))
        }
        let name = "\(state.service.capability)"
        guard state.service.isPermitted(caller, topic: state.open.topic) else {
            return answer(channel, id, name, started, .error(DataError(code: .notPermitted, message: "this device may not use \(state.service.capability)")))
        }
        guard requests.count < Self.maxRequestsInFlight else {
            return answer(channel, id, name, started, .error(DataError(code: .limit, message: "at most \(Self.maxRequestsInFlight) requests at once per connection")))
        }
        requestCount += 1
        let token = requestCount
        let service = state.service
        let open = state.open
        let task = Task { [weak self] in
            let response: DataResponse
            do throws(DataError) {
                response = .ok(try await service.request(request, on: open, for: caller))
            } catch {
                response = .error(error)
            }
            await self?.completed(token, channel, id, name, started, response)
        }
        requests[token] = InFlight(channel: channel, task: task)
    }

    /// Drops the response when its request was cancelled (its channel or the connection closed).
    private func completed(_ token: UInt64, _ channel: UInt32, _ id: UInt32, _ name: String, _ started: Duration, _ response: DataResponse) {
        guard requests.removeValue(forKey: token) != nil, channels[channel] != nil else {
            logger.notice("data: request \(name, privacy: .public) channel \(channel, privacy: .public) \(self.pinText, privacy: .public): cancelled")
            return
        }
        answer(channel, id, name, started, response)
    }

    private func answer(_ channel: UInt32, _ id: UInt32, _ name: String, _ started: Duration, _ response: DataResponse) {
        var frame = DataFrame.response(channel: channel, requestID: id, response)
        if let size = try? frame.encoded().count, size > limits.maxMessageBytes {
            frame = .response(channel: channel, requestID: id, .error(DataError(code: .failed, message: "the response is larger than the message limit")))
        }
        let milliseconds = (hub.clock.now - started) / .milliseconds(1)
        let outcome = if case .error(let error) = response { "error \(error.code)" } else { "ok" }
        logger.notice("data: request \(name, privacy: .public) channel \(channel, privacy: .public) \(self.pinText, privacy: .public): \(outcome, privacy: .public) in \(Int(milliseconds), privacy: .public) ms")
        enqueue(frame)
    }

    /// What the status report shows: each channel's service, topic and state, never its params.
    func status() -> BelfryStatusReport.DataConnection {
        BelfryStatusReport.DataConnection(connectedAt: connectedAt, subscriptions: channels.sorted { $0.key < $1.key }.map { channel, state in
            BelfryStatusReport.DataSubscription(channel: channel, service: state.open.service, version: state.open.version,
                                                topic: state.open.topic, paused: state.paused)
        })
    }

    private func logClosed(_ channel: UInt32, _ state: Channel, why: String) {
        let seconds = (hub.clock.now - state.openedAt).components.seconds
        logger.notice("data: \(why, privacy: .public) \(state.service.capability, privacy: .public) channel \(channel, privacy: .public) \(self.pinText, privacy: .public) after \(seconds, privacy: .public) s, \(state.bytes, privacy: .public) bytes")
    }
}
