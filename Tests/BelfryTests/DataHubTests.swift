// DataHubTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import HTTPCore
import Testing

/// The fake service: topic `state` with params `{source, interval, size?}`, sampled as
/// `{"n": count}` per source, a source named `fail` or `gone` that fails, an `echo` request, and a
/// `slow` request that waits until `releaseSlow()` or until it is cancelled.
/// Offered to controlOwn; `aggregate/1` is also offered to observers.
final class FakeDataService: DataService, @unchecked Sendable {
    struct Params: Codable {
        var source: String
        var interval: Double
        var size: Int?
    }

    struct Sample: Codable, Equatable {
        var n: Int
        var padding: String?
    }

    let name: String
    let version = 1
    let forObservers: Bool
    let permissions: DevicePermissions
    let dialect: String?
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var stopCount = 0
    private var slow: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var slowReleases = 0
    /// Each `slow` request's params as it starts.
    let slowStarts: AsyncStream<JSONValue>
    private let slowStarted: AsyncStream<JSONValue>.Continuation
    /// Each `slow` request's params once it has been cancelled.
    let slowCancels: AsyncStream<JSONValue>
    private let slowCancelled: AsyncStream<JSONValue>.Continuation

    init(name: String = "fake", forObservers: Bool = false, permissions: DevicePermissions = .controlOwn,
         dialect: String? = nil) {
        self.name = name
        self.forObservers = forObservers
        self.permissions = permissions
        self.dialect = dialect
        (slowStarts, slowStarted) = AsyncStream.makeStream()
        (slowCancels, slowCancelled) = AsyncStream.makeStream()
    }

    /// Lets one waiting (or the next) `slow` request answer.
    func releaseSlow() {
        let waiting = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let (id, continuation) = slow.first else {
                slowReleases += 1
                return nil
            }
            slow[id] = nil
            return continuation
        }
        waiting?.resume(returning: true)
    }

    private func waitSlow() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let outcome: Bool? = lock.withLock {
                    if Task.isCancelled { return false }
                    if slowReleases > 0 {
                        slowReleases -= 1
                        return true
                    }
                    slow[id] = continuation
                    return nil
                }
                if let outcome { continuation.resume(returning: outcome) }
            }
        } onCancel: {
            lock.withLock { slow.removeValue(forKey: id) }?.resume(returning: false)
        }
    }

    func samples(_ source: String) -> Int { lock.withLock { counts[source, default: 0] } }
    var stops: Int { lock.withLock { stopCount } }

    func isOffered(to caller: Caller) -> Bool {
        forObservers || caller.permissions.isSuperset(of: permissions)
    }

    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == "state" else { throw DataError(code: .unknownRequest) }
        guard let params = try? (open.params ?? .null).decode(Params.self), params.interval > 0 else {
            throw DataError(code: .badParams, message: "interval must be positive")
        }
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: params.source,
                                    interval: .milliseconds(Int(params.interval * 1000))) { [self] in
            let n = lock.withLock {
                counts[params.source, default: 0] += 1
                return counts[params.source]!
            }
            if params.source == "fail" { throw CancellationError() }
            if params.source == "gone" { throw DataEnded(reason: .targetEnded) }
            return try BelfryJSON.encoder().encode(Sample(n: n, padding: params.size.map { String(repeating: "x", count: $0) }))
        }
    }

    func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        switch request.name {
        case "echo":
            return request.params ?? .null
        case "slow":
            let params = request.params ?? .null
            slowStarted.yield(params)
            guard await waitSlow() else {
                slowCancelled.yield(params)
                throw DataError(code: .failed, message: "cancelled")
            }
            return params
        default:
            throw DataError(code: .unknownRequest)
        }
    }

    func stop() async { lock.withLock { stopCount += 1 } }
}

/// An in-process data connection: frames the client sends go in, frames the hub sends come out.
final class PipeTransport: DataTransport, @unchecked Sendable {
    let sent: AsyncStream<Data>
    private let sentSink: AsyncStream<Data>.Continuation
    let inbound: AsyncStream<Data>
    let inboundSink: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var code: UInt16?
    private var reason = ""
    private var closeWaiters: [CheckedContinuation<UInt16, Never>] = []
    private var passes = Int.max
    private var held: [CheckedContinuation<Void, Never>] = []
    private var heldWatchers: [CheckedContinuation<Void, Never>] = []

    init() {
        (sent, sentSink) = AsyncStream.makeStream()
        (inbound, inboundSink) = AsyncStream.makeStream()
    }

    /// Lets `count` more sends through, then holds the rest until `release()`.
    func hold(after count: Int) { lock.withLock { passes = count } }

    func release() {
        let waiting = lock.withLock {
            passes = .max
            defer { held.removeAll() }
            return held
        }
        for continuation in waiting { continuation.resume() }
    }

    /// Returns once a send is being held.
    func waitUntilHeld() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock {
                if !held.isEmpty { return true }
                heldWatchers.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func send(_ data: Data) async throws {
        let wait = lock.withLock { () -> Bool in
            if passes > 0 {
                passes -= passes == .max ? 0 : 1
                return false
            }
            return true
        }
        if wait {
            await withCheckedContinuation { continuation in
                let watchers = lock.withLock {
                    held.append(continuation)
                    defer { heldWatchers.removeAll() }
                    return heldWatchers
                }
                for watcher in watchers { watcher.resume() }
            }
        }
        sentSink.yield(data)
    }

    func close(code: UInt16, reason: String) async {
        let waiters = lock.withLock { () -> [CheckedContinuation<UInt16, Never>]? in
            guard self.code == nil else { return nil }
            self.code = code
            self.reason = reason
            defer { closeWaiters.removeAll() }
            return closeWaiters
        }
        guard let waiters else { return }
        sentSink.finish()
        inboundSink.finish()
        for waiter in waiters { waiter.resume(returning: code) }
    }

    /// The code the hub closed with, once it has.
    func closed() async -> UInt16 {
        await withCheckedContinuation { continuation in
            let code = lock.withLock { () -> UInt16? in
                if let code { return code }
                closeWaiters.append(continuation)
                return nil
            }
            if let code { continuation.resume(returning: code) }
        }
    }

    /// The code and reason the hub closed with, once it has.
    func closedWithReason() async -> (code: UInt16, reason: String) {
        let code = await closed()
        return (code, lock.withLock { reason })
    }
}

/// A client of a `DataHub` over a `PipeTransport`.
final class DataPipe: @unchecked Sendable {
    let transport = PipeTransport()
    private let task: Task<Void, Never>
    private var iterator: AsyncStream<Data>.Iterator
    private var buffer: [DataFrame] = []

    init(_ hub: DataHub, devices: any PairedDeviceStore, pin: KeyPin?, holdAfter: Int? = nil) {
        let transport = self.transport
        if let holdAfter { transport.hold(after: holdAfter) }
        iterator = transport.sent.makeAsyncIterator()
        task = Task { await hub.serve(transport: transport, inbound: transport.inbound, pin: pin, devices: devices) }
    }

    func send(_ frame: DataFrame) throws {
        transport.inboundSink.yield(try frame.encoded())
    }

    /// The first frame (buffered or new) that `matches`; others are kept for later calls. Nil
    /// once the connection has closed.
    func take(_ matches: (DataFrame) -> Bool = { _ in true }) async throws -> DataFrame? {
        if let index = buffer.firstIndex(where: matches) { return buffer.remove(at: index) }
        while let data = await iterator.next() {
            let frame = try DataFrame(decoding: data)
            if matches(frame) { return frame }
            buffer.append(frame)
        }
        return nil
    }

    func snapshot(_ channel: UInt32) async throws -> (seq: UInt64, sample: FakeDataService.Sample)? {
        let frame = try await take {
            if case .snapshot(channel, _, _) = $0 { true } else { false }
        }
        guard case .snapshot(_, let seq, _) = frame, let sample = try frame?.decodePayload(FakeDataService.Sample.self) else { return nil }
        return (seq, sample)
    }

    func control(_ channel: UInt32) async throws -> DataFrame? {
        try await take {
            switch $0 {
            case .snapshot, .events: false
            default: $0.channel == channel
            }
        }
    }

    func open(_ channel: UInt32, service: String = "fake", version: Int = 1, topic: String = "state",
              source: String = "a", interval: Double = 1, size: Int? = nil) throws {
        var params: [String: JSONValue] = ["source": .string(source), "interval": .double(interval)]
        if let size { params["size"] = .int(Int64(size)) }
        try send(.open(channel: channel, DataOpen(service: service, version: version, topic: topic, params: .object(params))))
    }

    /// Ends the connection from the client side and waits until the hub has let it go.
    func disconnect() async {
        transport.inboundSink.finish()
        await task.value
    }

    func refusal(_ channel: UInt32) async throws -> DataErrorCode? {
        guard case .refused(_, let error) = try await control(channel) else { return nil }
        return error.code
    }
}

struct DataFixture {
    static let book = KeyPin(hex: String(repeating: "b", count: 64))
    static let watcher = KeyPin(hex: String(repeating: "c", count: 64))

    let clock = ManualDataClock()
    let fake = FakeDataService()
    let aggregate = FakeDataService(name: "aggregate", forObservers: true)
    let devices = InMemoryPairedDeviceStore([
        PairedDevice(pin: book, name: "book", pairedAt: Date()),
        PairedDevice(pin: watcher, name: "watcher", pairedAt: Date(), permissions: [.observeOthers]),
    ])
    let hub: DataHub

    init(limits: DataLimits = .standard) {
        hub = DataHub(services: [fake, aggregate], limits: limits, clock: clock, epoch: "epoch-1")
    }

    func connect(_ pin: KeyPin? = Self.book, holdAfter: Int? = nil) async throws -> DataPipe {
        let pipe = DataPipe(hub, devices: devices, pin: pin, holdAfter: holdAfter)
        return pipe
    }

    /// Connects and reads `hello`.
    func connected(_ pin: KeyPin = Self.book, holdAfter: Int? = nil) async throws -> (DataPipe, DataHello) {
        let pipe = try await connect(pin, holdAfter: holdAfter)
        guard case .hello(let hello) = try await pipe.take() else { throw DataTestError.noHello }
        return (pipe, hello)
    }
}

enum DataTestError: Error {
    case noHello
}

@Suite(.timeLimit(.minutes(1))) struct DataHubTests {
    @Test func helloListsWhatTheDeviceMayUseWithTheLimits() async throws {
        let fixture = DataFixture()
        let (book, hello) = try await fixture.connected()
        #expect(hello == DataHello(epoch: "epoch-1", capabilities: ["fake/1", "aggregate/1"], limits: .standard))
        #expect(fixture.hub.capabilities == ["fake/1", "aggregate/1"])

        let (watcher, watcherHello) = try await fixture.connected(DataFixture.watcher)
        #expect(watcherHello.capabilities == ["aggregate/1"])
        try watcher.open(1)
        #expect(try await watcher.refusal(1) == .notPermitted)
        try watcher.open(2, service: "aggregate")
        #expect(try await watcher.control(2) == .opened(channel: 2, DataOpened(service: "aggregate", version: 1)))
        await watcher.disconnect()
        await book.disconnect()
    }

    @Test func unpairedOrUnidentifiedCallersAreClosed1008() async throws {
        let fixture = DataFixture()
        let cases: [(KeyPin?, String)] = [(nil, "not permitted: the server can't identify this device"),
                                          (KeyPin(hex: String(repeating: "d", count: 64)), "not permitted: this device is not paired")]
        for (pin, reason) in cases {
            let pipe = try await fixture.connect(pin)
            let closed = await pipe.transport.closedWithReason()
            #expect(closed.code == 1008)
            #expect(closed.reason == reason)
            #expect(try await pipe.take() == nil)
        }
        #expect(await fixture.hub.connectionCount == 0)
    }

    @Test func opensAreCheckedAndRefusedWithCodes() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.open(0)
        #expect(try await pipe.refusal(0) == .badChannel)
        try pipe.open(1, service: "nope")
        #expect(try await pipe.refusal(1) == .unknownService)
        try pipe.open(1, version: 2)
        #expect(try await pipe.refusal(1) == .unsupportedVersion)
        try pipe.open(1, topic: "other")
        #expect(try await pipe.refusal(1) == .unknownRequest)
        try pipe.open(1, interval: -1)
        #expect(try await pipe.refusal(1) == .badParams)
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try pipe.open(1)
        #expect(try await pipe.refusal(1) == .badChannel)
        await pipe.disconnect()
        #expect(await fixture.hub.producerCount == 0)
    }

    @Test func snapshotsFollowTheIntervalWithSeqFromOne() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.open(1, interval: 2)
        #expect(try await pipe.snapshot(1)! == (1, FakeDataService.Sample(n: 1)))
        #expect(await fixture.clock.sleepers() == [.seconds(2)])
        fixture.clock.advance(by: .seconds(1))
        fixture.clock.advance(by: .seconds(1))
        #expect(try await pipe.snapshot(1)! == (2, FakeDataService.Sample(n: 2)))

        // An interval under the minimum is raised to it (one snapshot a second).
        try pipe.open(2, source: "b", interval: 0.1)
        #expect(try await pipe.control(2) == .opened(channel: 2, DataOpened(service: "fake", version: 1)))
        #expect(try await pipe.snapshot(2)! == (1, FakeDataService.Sample(n: 1)))
        #expect(await fixture.clock.sleepers { $0.count == 2 } == [.seconds(3), .seconds(4)])

        // Closing ends the subscription; the channel may be opened again and counts from 1.
        try pipe.send(.close(channel: 2))
        try pipe.send(.request(channel: 2, requestID: 7, DataRequest(name: "echo")))
        #expect(try await pipe.control(2) == .response(channel: 2, requestID: 7, .error(DataError(code: .badChannel, message: "channel 2 has no subscription"))))
        #expect(await fixture.hub.producerCount == 1)
        try pipe.open(2, source: "b")
        #expect(try await pipe.snapshot(2)! == (1, FakeDataService.Sample(n: 2)))
        await pipe.disconnect()
    }

    @Test func subscribersShareOneProducerEachAtItsOwnInterval() async throws {
        let fixture = DataFixture()
        let (fast, _) = try await fixture.connected()
        let (slow, _) = try await fixture.connected()
        try fast.open(1, interval: 1)
        #expect(try await fast.snapshot(1)! == (1, FakeDataService.Sample(n: 1)))
        #expect(await fixture.clock.sleepers() == [.seconds(1)])
        try slow.open(5, interval: 3)
        // Joining a running producer gets a fresh sample at once; the fast subscriber, not due yet, doesn't.
        #expect(try await slow.snapshot(5)! == (1, FakeDataService.Sample(n: 2)))
        #expect(await fixture.hub.producerCount == 1)

        for n in 3...4 {
            fixture.clock.advance(by: .seconds(1))
            #expect(try await fast.snapshot(1)! == (UInt64(n - 1), FakeDataService.Sample(n: n)))
        }
        fixture.clock.advance(by: .seconds(1))
        #expect(try await fast.snapshot(1)! == (4, FakeDataService.Sample(n: 5)))
        #expect(try await slow.snapshot(5)! == (2, FakeDataService.Sample(n: 5)))
        #expect(fixture.fake.samples("a") == 5)

        await fast.disconnect()
        #expect(await fixture.hub.producerCount == 1)
        await slow.disconnect()
        #expect(await fixture.hub.producerCount == 0)
    }

    @Test func pausedChannelsGetNothingAndResumeWithOneFreshSnapshot() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.open(1)
        #expect(try await pipe.snapshot(1)! == (1, FakeDataService.Sample(n: 1)))
        #expect(await fixture.clock.sleepers() == [.seconds(1)])
        try pipe.send(.pause(channel: 1))
        // With every subscriber paused the producer stops sampling.
        _ = await fixture.clock.sleepers { $0.isEmpty }
        fixture.clock.advance(by: .seconds(5))
        #expect(fixture.fake.samples("a") == 1)
        try pipe.send(.resume(channel: 1))
        #expect(try await pipe.snapshot(1)! == (2, FakeDataService.Sample(n: 2)))
        #expect(await fixture.clock.sleepers() == [.seconds(6)])
        await pipe.disconnect()
    }

    @Test func aSlowClientGetsOnlyTheNewestSnapshot() async throws {
        let fixture = DataFixture()
        // hello and opened go out; the first snapshot's send is held.
        let (pipe, _) = try await fixture.connected(holdAfter: 2)
        try pipe.open(1)
        await pipe.transport.waitUntilHeld()
        for second in 1...3 {
            fixture.clock.advance(by: .seconds(1))
            _ = await fixture.clock.sleepers { $0 == [.seconds(second + 1)] }
        }
        #expect(fixture.fake.samples("a") == 4)
        pipe.transport.release()
        #expect(try await pipe.snapshot(1)! == (1, FakeDataService.Sample(n: 1)))
        #expect(try await pipe.snapshot(1)! == (2, FakeDataService.Sample(n: 4)))
        await pipe.disconnect()
    }

    @Test func opensAndRequestsShareTheBudgetButPauseResumeAndCloseNeverCount() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        // Far more pauses, resumes and closes than the burst of 20.
        for _ in 0..<150 {
            try pipe.send(.pause(channel: 1))
            try pipe.send(.resume(channel: 1))
            try pipe.send(.close(channel: 99))
        }
        for channel in UInt32(2)...19 {
            try pipe.open(channel)
            #expect(try await pipe.control(channel) == .opened(channel: channel, DataOpened(service: "fake", version: 1)))
        }
        try pipe.send(.request(channel: 1, requestID: 1, DataRequest(name: "echo", params: .int(1))))
        #expect(try await pipe.control(1) == .response(channel: 1, requestID: 1, .ok(.int(1))))
        // The bucket is empty: 19 opens and one request.
        try pipe.open(20)
        #expect(try await pipe.refusal(20) == .limit)
        try pipe.send(.request(channel: 1, requestID: 2, DataRequest(name: "echo")))
        guard case .response(_, 2, .error(let error)) = try await pipe.control(1) else { Issue.record("no response"); return }
        #expect(error.code == .limit)
        for _ in 0..<50 { try pipe.send(.close(channel: 98)); try pipe.send(.pause(channel: 1)); try pipe.send(.resume(channel: 1)) }
        try pipe.send(.close(channel: 1))
        // A minute's rate is one a second.
        fixture.clock.advance(by: .seconds(1))
        try pipe.open(20)
        #expect(try await pipe.control(20) == .opened(channel: 20, DataOpened(service: "fake", version: 1)))
        await pipe.disconnect()
    }

    @Test func subscriptionsPerConnectionAreLimited() async throws {
        var limits = DataLimits.standard
        limits.subscriptionsPerConnection = 2
        let fixture = DataFixture(limits: limits)
        let (first, _) = try await fixture.connected()
        try first.open(1)
        try first.open(2, source: "b")
        try first.open(3, source: "c")
        #expect(try await first.refusal(3) == .limit)
        await first.disconnect()
        #expect(await fixture.hub.connectionCount == 0)
    }

    // 0199: a connection the network cut keeps counting until the keepalive ends it, so a refusal
    // here (it was 1008, final) shut out a device that reconnected twice within that time.
    @Test func aConnectionPastTheLimitReplacesTheDevicesOldestWith1013() async throws {
        let fixture = DataFixture()
        let (first, _) = try await fixture.connected()
        try first.open(1)
        #expect(try await first.snapshot(1) != nil)
        let (second, _) = try await fixture.connected()
        let (watcher, _) = try await fixture.connected(DataFixture.watcher)
        let (otherWatcher, _) = try await fixture.connected(DataFixture.watcher)

        let (third, hello) = try await fixture.connected()
        #expect(hello.limits.connectionsPerDevice == 2)
        let closed = await first.transport.closedWithReason()
        #expect(closed.code == 1013)
        #expect(closed.reason == BelfryCloseReason.replacedByNewerConnection)
        #expect(closed.reason == "replaced by a newer data connection from this device")
        #expect(Int(closed.code) == BelfryCloseCode.tryAgainLater)
        await first.disconnect()
        #expect(await fixture.hub.connectionCount == 4)
        let status = await fixture.hub.connectionStatus()
        #expect(status[DataFixture.book]?.count == 2)
        #expect(status[DataFixture.watcher]?.count == 2)

        // The device's other connection and the other device's are untouched.
        for (pipe, service) in [(second, "fake"), (third, "fake"), (watcher, "aggregate"), (otherWatcher, "aggregate")] {
            try pipe.open(7, service: service)
            #expect(try await pipe.control(7) == .opened(channel: 7, DataOpened(service: service, version: 1)))
        }

        // The next one replaces the oldest left, `second`, not the newest.
        let (fourth, _) = try await fixture.connected()
        #expect(await second.transport.closedWithReason().code == 1013)
        try third.open(8)
        #expect(try await third.control(8) == .opened(channel: 8, DataOpened(service: "fake", version: 1)))
        for pipe in [second, third, fourth, watcher, otherWatcher] { await pipe.disconnect() }
        #expect(await fixture.hub.connectionCount == 0)
        #expect(await fixture.hub.producerCount == 0)
    }

    @Test func theCloseReasonsClientsMatchAreUnchanged() {
        #expect(BelfryCloseCode.policy == 1008)
        #expect(BelfryCloseCode.tryAgainLater == 1013)
        #expect(BelfryCloseReason.notPaired == "not permitted: this device is not paired")
        #expect(BelfryCloseReason.notIdentified == "not permitted: the server can't identify this device")
        #expect(BelfryCloseReason.deviceUnpaired == "device unpaired")
        #expect(BelfryCloseReason.ownerChanged == "account owner changed")
        #expect(BelfryCloseReason.ownerRemoved == "account owner removed")
        #expect(BelfryCloseReason.serverRestarting == "server restarting")
        #expect(BelfryCloseReason.permissionsChanged == "device permissions changed")
        #expect(BelfryServer.message(for: .notPermitted(Caller.unpaired)) == BelfryCloseReason.notPaired)
        #expect(BelfryServer.message(for: .notPermitted(Caller.unidentified)) == BelfryCloseReason.notIdentified)
        #expect(LiveStreams.Drop.unpaired == LiveStreams.Drop(code: 1008, reason: "device unpaired"))
    }

    @Test func requestsAreAnsweredAndRecheckedEveryTime() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try pipe.send(.request(channel: 1, requestID: 1, DataRequest(name: "echo", params: .string("hi"))))
        #expect(try await pipe.control(1) == .response(channel: 1, requestID: 1, .ok(.string("hi"))))
        try pipe.send(.request(channel: 1, requestID: 2, DataRequest(name: "diff")))
        #expect(try await pipe.control(1) == .response(channel: 1, requestID: 2, .error(DataError(code: .unknownRequest))))

        // Permissions are read from the store on every request.
        var device = try #require(fixture.devices.device(for: DataFixture.book))
        device.permissions = [.observeOthers]
        fixture.devices.save(device)
        try pipe.send(.request(channel: 1, requestID: 3, DataRequest(name: "echo")))
        guard case .response(_, 3, .error(let error)) = try await pipe.control(1) else { Issue.record("no response"); return }
        #expect(error.code == .notPermitted)

        fixture.devices.remove(DataFixture.book)
        try pipe.send(.request(channel: 1, requestID: 4, DataRequest(name: "echo")))
        let closed = await pipe.transport.closedWithReason()
        #expect(closed.code == 1008)
        #expect(closed.reason == "not permitted: this device is not paired")
        await pipe.disconnect()
        #expect(await fixture.hub.producerCount == 0)
    }

    @Test func aSlowRequestHoldsUpNoOtherFrame() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        var starts = fixture.fake.slowStarts.makeAsyncIterator()
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try pipe.open(2, source: "b")
        #expect(try await pipe.control(2) == .opened(channel: 2, DataOpened(service: "fake", version: 1)))
        try pipe.send(.request(channel: 2, requestID: 1, DataRequest(name: "slow", params: .int(1))))
        #expect(await starts.next() == .int(1))

        try pipe.send(.pause(channel: 1))
        try pipe.send(.request(channel: 1, requestID: 2, DataRequest(name: "echo", params: .int(2))))
        #expect(try await pipe.control(1) == .response(channel: 1, requestID: 2, .ok(.int(2))))
        let subscriptions = await fixture.hub.connectionStatus()[DataFixture.book]?.first?.subscriptions ?? []
        #expect(subscriptions.first { $0.channel == 1 }?.paused == true)
        try pipe.open(3, source: "c")
        #expect(try await pipe.control(3) == .opened(channel: 3, DataOpened(service: "fake", version: 1)))
        try pipe.send(.resume(channel: 1))
        try pipe.send(.request(channel: 2, requestID: 3, DataRequest(name: "echo", params: .int(3))))
        #expect(try await pipe.control(2) == .response(channel: 2, requestID: 3, .ok(.int(3))))

        fixture.fake.releaseSlow()
        #expect(try await pipe.control(2) == .response(channel: 2, requestID: 1, .ok(.int(1))))
        await pipe.disconnect()
    }

    @Test func closingAChannelCancelsItsRequestsAndNoResponseFollows() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        var starts = fixture.fake.slowStarts.makeAsyncIterator()
        var cancels = fixture.fake.slowCancels.makeAsyncIterator()
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try pipe.send(.request(channel: 1, requestID: 1, DataRequest(name: "slow", params: .int(1))))
        #expect(await starts.next() == .int(1))
        try pipe.send(.close(channel: 1))
        #expect(await cancels.next() == .int(1))

        // The same channel opened again never gets the cancelled request's answer.
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try pipe.send(.request(channel: 1, requestID: 2, DataRequest(name: "echo", params: .int(2))))
        #expect(try await pipe.control(1) == .response(channel: 1, requestID: 2, .ok(.int(2))))
        await pipe.disconnect()
        #expect(try await pipe.take { if case .response(_, 1, _) = $0 { true } else { false } } == nil)
    }

    @Test func closingTheConnectionOrAHandOffCancelsItsRequests() async throws {
        let fixture = DataFixture()
        var starts = fixture.fake.slowStarts.makeAsyncIterator()
        var cancels = fixture.fake.slowCancels.makeAsyncIterator()
        let (first, _) = try await fixture.connected()
        try first.open(1)
        #expect(try await first.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try first.send(.request(channel: 1, requestID: 1, DataRequest(name: "slow", params: .int(1))))
        #expect(await starts.next() == .int(1))
        await first.disconnect()
        #expect(await cancels.next() == .int(1))

        let (second, _) = try await fixture.connected()
        try second.open(1)
        #expect(try await second.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try second.send(.request(channel: 1, requestID: 2, DataRequest(name: "slow", params: .int(2))))
        #expect(await starts.next() == .int(2))
        await fixture.hub.handOff()
        #expect(await second.transport.closed() == 1013)
        #expect(await cancels.next() == .int(2))
        #expect(try await second.take { if case .response = $0 { true } else { false } } == nil)
        await second.disconnect()
    }

    @Test func aConnectionRunsAtMostEightRequestsAtOnce() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        var starts = fixture.fake.slowStarts.makeAsyncIterator()
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        for id in UInt32(1)...8 {
            try pipe.send(.request(channel: 1, requestID: id, DataRequest(name: "slow", params: .int(Int64(id)))))
        }
        var started: Set<JSONValue> = []
        for _ in 1...8 { started.insert(try #require(await starts.next())) }
        #expect(started.count == 8)

        try pipe.send(.request(channel: 1, requestID: 9, DataRequest(name: "slow", params: .int(9))))
        guard case .response(_, 9, .error(let error)) = try await pipe.control(1) else { Issue.record("no response"); return }
        #expect(error.code == .limit)

        fixture.fake.releaseSlow()
        guard case .response(_, let id, .ok) = try await pipe.control(1) else { Issue.record("no response"); return }
        #expect((1...8).contains(id))
        try pipe.send(.request(channel: 1, requestID: 10, DataRequest(name: "slow", params: .int(10))))
        #expect(await starts.next() == .int(10))
        for _ in 1...8 { fixture.fake.releaseSlow() }
        var answered: Set<UInt32> = [id]
        for _ in 1...8 {
            guard case .response(_, let id, .ok) = try await pipe.control(1) else { Issue.record("no response"); return }
            answered.insert(id)
        }
        #expect(answered == Set(1...8).union([10]))
        await pipe.disconnect()
    }

    @Test func oversizedSnapshotsAndResponsesFail() async throws {
        var limits = DataLimits.standard
        limits.maxMessageBytes = 200
        let fixture = DataFixture(limits: limits)
        let (pipe, _) = try await fixture.connected()
        try pipe.open(1, size: 300)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        #expect(try await pipe.control(1) == .ended(channel: 1, DataEnded(reason: .failed, message: "the snapshot is larger than the message limit")))
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        try pipe.send(.request(channel: 1, requestID: 1, DataRequest(name: "echo", params: .string(String(repeating: "y", count: 300)))))
        guard case .response(_, 1, .error(let error)) = try await pipe.control(1) else { Issue.record("no response"); return }
        #expect(error.code == .failed)
        await pipe.disconnect()
    }

    @Test func aFailingProducerEndsItsSubscribers() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.open(1, source: "fail")
        try pipe.open(2, source: "fail")
        try pipe.open(3, source: "gone")
        #expect(try await pipe.take { if case .ended(1, _) = $0 { true } else { false } } == .ended(channel: 1, DataEnded(reason: .failed)))
        #expect(try await pipe.take { if case .ended(3, _) = $0 { true } else { false } } == .ended(channel: 3, DataEnded(reason: .targetEnded)))
        // A channel that ended may be opened again.
        try pipe.open(3, source: "a")
        #expect(try await pipe.snapshot(3)! == (1, FakeDataService.Sample(n: 1)))
        await pipe.disconnect()
        #expect(await fixture.hub.producerCount == 0)
    }

    @Test func malformedFramesCloseTheConnectionAndUnknownTypesAreSkipped() async throws {
        let fixture = DataFixture()
        let (pipe, _) = try await fixture.connected()
        pipe.transport.inboundSink.yield(Data([17, 0, 0, 0, 1]))
        pipe.transport.inboundSink.yield(Data([40, 0, 0, 0, 1, 9]))
        try pipe.open(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        pipe.transport.inboundSink.yield(Data([2, 0, 0, 0, 1, 0x7B]))
        #expect(await pipe.transport.closed() == 1002)
        await pipe.disconnect()
    }

    @Test func aHandOffClosesEveryConnection1013AndStopsTheServices() async throws {
        let fixture = DataFixture()
        let (first, _) = try await fixture.connected()
        let (second, _) = try await fixture.connected(DataFixture.watcher)
        try first.open(1)
        #expect(try await first.snapshot(1) != nil)
        await fixture.hub.handOff()
        #expect(await first.transport.closed() == 1013)
        #expect(await second.transport.closed() == 1013)
        #expect(fixture.fake.stops == 1 && fixture.aggregate.stops == 1)
        #expect(await fixture.hub.producerCount == 0)
        let refused = try await fixture.connect()
        let closed = await refused.transport.closedWithReason()
        #expect(closed.code == 1013)
        #expect(closed.reason == "server restarting")
        #expect(try await refused.take() == nil)
        for pipe in [first, second, refused] { await pipe.disconnect() }

        await fixture.hub.cancelHandOff()
        let (again, _) = try await fixture.connected()
        await again.disconnect()
    }

    @Test func statusListsEachDevicesSubscriptionsButNeverTheirParams() async throws {
        let fixture = DataFixture()
        #expect(await fixture.hub.connectionStatus().isEmpty)
        let (book, _) = try await fixture.connected()
        let (watcher, _) = try await fixture.connected(DataFixture.watcher)
        try book.open(2, source: "/Users/someone/private")
        try book.open(1, source: "b")
        try book.send(.pause(channel: 2))
        // Frames are handled in order: once the echo is answered, the pause has been applied.
        try book.send(.request(channel: 1, requestID: 1, DataRequest(name: "echo", params: .int(1))))
        #expect(try await book.control(1) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
        #expect(try await book.control(1) == .response(channel: 1, requestID: 1, .ok(.int(1))))
        #expect(try await book.control(2) == .opened(channel: 2, DataOpened(service: "fake", version: 1)))
        try watcher.open(3, service: "aggregate")
        #expect(try await watcher.control(3) == .opened(channel: 3, DataOpened(service: "aggregate", version: 1)))

        let status = await fixture.hub.connectionStatus()
        #expect(status.count == 2)
        let bookConnections = try #require(status[DataFixture.book])
        #expect(bookConnections.count == 1)
        #expect(bookConnections.first?.subscriptions == [
            .init(channel: 1, service: "fake", version: 1, topic: "state", paused: false),
            .init(channel: 2, service: "fake", version: 1, topic: "state", paused: true),
        ])
        #expect(status[DataFixture.watcher]?.first?.subscriptions == [
            .init(channel: 3, service: "aggregate", version: 1, topic: "state", paused: false),
        ])
        let json = String(decoding: try BelfryJSON.encoder().encode(bookConnections), as: UTF8.self)
        #expect(!json.contains("private") && !json.contains("source") && !json.contains("interval"))

        try book.send(.resume(channel: 2))
        try book.send(.close(channel: 1))
        try book.send(.request(channel: 2, requestID: 2, DataRequest(name: "echo", params: .int(2))))
        #expect(try await book.control(2) == .response(channel: 2, requestID: 2, .ok(.int(2))))
        #expect(await fixture.hub.connectionStatus()[DataFixture.book]?.first?.subscriptions == [
            .init(channel: 2, service: "fake", version: 1, topic: "state", paused: false),
        ])

        await book.disconnect()
        await watcher.disconnect()
        #expect(await fixture.hub.connectionStatus().isEmpty)
    }

    @Test func connectNeedsTheOwnersTokenOnABoundServer() {
        #expect(AccountGate.need(method: .get, path: DataConnectionProtocol.path, query: "") == .signedIn)
    }
}

/// `/v1/connect` over the pinned mutual-TLS listener, as a paired device reaches it.
@Suite(.timeLimit(.minutes(1))) struct DataConnectionEndToEndTests {
    func connect(_ server: LoopbackServer, _ identity: DeviceIdentity) -> URLSessionWebSocketTask {
        let session = URLSession(configuration: .ephemeral,
                                 delegate: PinningDelegate(serverPin: server.serverIdentity.pin, identity: identity.secIdentity),
                                 delegateQueue: nil)
        let task = session.webSocketTask(with: URL(string: "wss://127.0.0.1:\(server.port)\(DataConnectionProtocol.path)")!)
        task.resume()
        return task
    }

    func receive(_ task: URLSessionWebSocketTask) async throws -> DataFrame {
        guard case .data(let data) = try await task.receive() else { throw DataTestError.noHello }
        return try DataFrame(decoding: data)
    }

    @Test func aPairedDeviceSubscribesAndIsDroppedWhenUnpaired() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let hub = DataHub(services: [FakeDataService()])
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            #expect(try await server.client(book).info().capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, "fake/1"])
            let task = connect(server, book)
            #expect(try await receive(task) == .hello(DataHello(epoch: hub.epoch, capabilities: ["fake/1"], limits: .standard)))
            let open = DataOpen(service: "fake", version: 1, topic: "state", params: .object(["source": .string("a"), "interval": .int(5)]))
            try await task.send(.data(DataFrame.open(channel: 1, open).encoded()))
            #expect(try await receive(task) == .opened(channel: 1, DataOpened(service: "fake", version: 1)))
            let snapshot = try await receive(task)
            #expect(try snapshot.decodePayload(FakeDataService.Sample.self) == FakeDataService.Sample(n: 1))
            #expect(server.server.liveStreams.count == 1)

            #expect(try server.server.unpair(book.pin) == 1)
            await #expect(throws: (any Error).self) { while true { _ = try await task.receive() } }
            #expect(task.closeCode == .policyViolation)
            #expect(task.closeReason == Data(BelfryCloseReason.deviceUnpaired.utf8))
            #expect(await hub.producerCount == 0)
        }
    }

    @Test func takingTheLogsBitAwayClosesTheConnectionAndHidesTheService() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let hub = DataHub(services: [FakeDataService(), FakeDataService(name: "logs", permissions: [.controlOwn, .logs])])
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let task = connect(server, book)
            #expect(try await receive(task) == .hello(DataHello(epoch: hub.epoch, capabilities: ["fake/1", "logs/1"], limits: .standard)))
            let open = DataOpen(service: "logs", version: 1, topic: "state", params: .object(["source": .string("a"), "interval": .int(5)]))
            try await task.send(.data(DataFrame.open(channel: 1, open).encoded()))
            #expect(try await receive(task) == .opened(channel: 1, DataOpened(service: "logs", version: 1)))
            _ = try await receive(task)

            #expect(try server.server.setPermissions([.controlOwn, .observeOthers], for: book.pin) != nil)
            await #expect(throws: (any Error).self) { while true { _ = try await task.receive() } }
            // 0072: 4001, not 1008, so clients reconnect. URLSession doesn't know 4001 either: it
            // reports 1005 and passes the close payload, code included, as the reason.
            let closed = BelfryCloseCode.decode(code: task.closeCode.rawValue, reason: task.closeReason)
            #expect(closed.code == BelfryCloseCode.permissionsChanged)
            #expect(closed.reason == BelfryCloseReason.permissionsChanged)
            #expect(await hub.producerCount == 0)

            let again = connect(server, book)
            #expect(try await receive(again) == .hello(DataHello(epoch: hub.epoch, capabilities: ["fake/1"], limits: .standard)))
            try await again.send(.data(DataFrame.open(channel: 1, open).encoded()))
            guard case .refused(channel: 1, let error) = try await receive(again) else { Issue.record("not refused"); return }
            #expect(error.code == .notPermitted)
            again.cancel(with: .normalClosure, reason: nil)
        }
    }

    /// 0074: a grant that changes what the device is offered closes its data connections with
    /// 4001, so the reconnect's `hello` lists the new service; its terminal streams stay open.
    @Test func grantingAServiceClosesTheConnectionAndTheReconnectOffersIt() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let open = DataOpen(service: "logs", version: 1, topic: "state", params: .object(["source": .string("a"), "interval": .int(5)]))
        let hub = DataHub(services: [FakeDataService(), FakeDataService(name: "logs", permissions: [.controlOwn, .logs], dialect: "macos")])
        try await LoopbackServer.with(pairedClients: [book], permissions: [.controlOwn, .observeOthers], dataHub: hub) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest())
            let terminal = FrameReader(client.stream(created.id, role: .controller))
            #expect(try await terminal.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await terminal.next() == .replayEnd)
            _ = try await terminal.next()
            let task = connect(server, book)
            #expect(try await receive(task) == .hello(DataHello(epoch: hub.epoch, capabilities: ["fake/1"], limits: .standard)))
            #expect(server.server.liveStreams.count(.terminal) == 1)
            #expect(server.server.liveStreams.count(.data) == 1)

            try server.server.setPermissions([.controlOwn, .observeOthers, .logs], for: book.pin)
            #expect(server.server.liveStreams.count(.data) == 0)
            #expect(server.server.liveStreams.count(.terminal) == 1)
            await #expect(throws: (any Error).self) { while true { _ = try await task.receive() } }
            let closed = BelfryCloseCode.decode(code: task.closeCode.rawValue, reason: task.closeReason)
            #expect(closed.code == BelfryCloseCode.permissionsChanged)
            #expect(closed.reason == BelfryCloseReason.permissionsChanged)

            let again = connect(server, book)
            #expect(try await receive(again) == .hello(DataHello(epoch: hub.epoch, capabilities: ["fake/1", "logs/1+macos"], limits: .standard)))
            try await again.send(.data(DataFrame.open(channel: 1, open).encoded()))
            #expect(try await receive(again) == .opened(channel: 1, DataOpened(service: "logs", version: 1)))

            // The terminal stream outlived the grant: unpairing is what ends it, by policy.
            #expect(try server.server.unpair(book.pin) == 2)
            await #expect(throws: BelfryStreamEnd.policy(reason: BelfryCloseReason.deviceUnpaired)) {
                while true { _ = try await terminal.next() }
            }
            await #expect(throws: (any Error).self) { while true { _ = try await again.receive() } }
            #expect(again.closeCode == .policyViolation)
        }
    }

    /// 0074: setting the bits a device already has, or granting one no service needs, closes nothing.
    @Test func aPermissionsChangeThatOffersNothingNewClosesNothing() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let hub = DataHub(services: [FakeDataService(), FakeDataService(name: "logs", permissions: [.controlOwn, .logs])])
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest())
            let terminal = FrameReader(client.stream(created.id, role: .controller))
            #expect(try await terminal.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await terminal.next() == .replayEnd)
            _ = try await terminal.next()
            let task = connect(server, book)
            #expect(try await receive(task) == .hello(DataHello(epoch: hub.epoch, capabilities: ["fake/1", "logs/1"], limits: .standard)))
            #expect(server.server.liveStreams.count == 2)

            try server.server.setPermissions(.standard, for: book.pin)
            #expect(server.server.liveStreams.count == 2)
            try server.server.setPermissions(.standard.union(.mcp), for: book.pin)
            #expect(server.server.liveStreams.count == 2)

            #expect(try server.server.unpair(book.pin) == 2)
            await #expect(throws: (any Error).self) { while true { _ = try await task.receive() } }
            #expect(task.closeCode == .policyViolation)
            #expect(task.closeReason == Data(BelfryCloseReason.deviceUnpaired.utf8))
            await #expect(throws: BelfryStreamEnd.policy(reason: BelfryCloseReason.deviceUnpaired)) {
                while true { _ = try await terminal.next() }
            }
        }
    }

    @Test func aHandOffEndsTheConnectionSoClientsSubscribeAgain() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let hub = DataHub(services: [FakeDataService()])
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let task = connect(server, book)
            guard case .hello = try await receive(task) else { Issue.record("no hello"); return }
            await hub.handOff()
            await #expect(throws: (any Error).self) { while true { _ = try await task.receive() } }
            // URLSession doesn't know 1013: it reports 1005 and passes the close payload, code included, as the reason.
            let payload = try #require(task.closeReason)
            #expect(payload.prefix(2) == Data([0x03, 0xF5]))
            #expect(String(decoding: payload.dropFirst(2), as: UTF8.self) == "server restarting")
        }
    }

    @Test func theLocalAgentSocketDoesNotOfferIt() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider())
        #expect(try await rawRequest(server.path, .get, DataConnectionProtocol.path).code == 404)
        try await server.stop()
    }

    @Test func aServerWithoutServicesAdvertisesOnlyItsFeatures() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            #expect(try await server.client(book).info().capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream])
            let task = connect(server, book)
            guard case .hello(let hello) = try await receive(task) else { Issue.record("no hello"); return }
            #expect(hello.capabilities.isEmpty)
            task.cancel(with: .normalClosure, reason: nil)
        }
    }
}
#endif
