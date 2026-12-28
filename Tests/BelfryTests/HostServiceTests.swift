// HostServiceTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryHost
import BelfryProtocol
@testable import BelfryServer
import BelfrySystem
import Foundation
import Synchronization
import Testing

/// A `HostReader` that returns scripted readings in order and then repeats the last.
final class FakeHostReader: HostReader {
    private let state: Mutex<(readings: [HostReading], reads: Int)>
    let groups: [String]

    init(_ readings: [HostReading], groups: [String] = [HostService.Group.memoryWired, HostService.Group.thermal]) {
        state = Mutex((readings, 0))
        self.groups = groups
    }

    var reads: Int { state.withLock { $0.reads } }

    func read() throws -> HostReading {
        try state.withLock { state in
            state.reads += 1
            guard let first = state.readings.first else { throw HostReaderError(call: "fake", code: 1) }
            if state.readings.count > 1 { state.readings.removeFirst() }
            return first
        }
    }

    static let bootedAt = Date(timeIntervalSince1970: 1_000_000)

    /// A reading whose cores have spent `ticks` (user, system, idle, nice) since boot.
    static func reading(_ ticks: [(UInt64, UInt64, UInt64, UInt64)]?, cores: Int = 2) -> HostReading {
        HostReading(coreCount: ticks?.count ?? cores,
                    cpuTicks: ticks?.map { CPUTicks(user: $0.0, system: $0.1, idle: $0.2, nice: $0.3) },
                    memory: HostSnapshot.Memory(totalBytes: 16 << 30, usedBytes: 6 << 30, wiredBytes: 2 << 30),
                    swap: HostSnapshot.Swap(totalBytes: 2 << 30, usedBytes: 1 << 20), pressure: .normal,
                    load: HostSnapshot.Load(one: 1.5, five: 1.25, fifteen: 1), thermal: HostSnapshot.Thermal(state: .fair),
                    bootedAt: bootedAt)
    }
}

@Suite(.timeLimit(.minutes(1))) struct HostServiceTests {
    static let now = Date(timeIntervalSince1970: 1_003_600)

    func caller(_ permissions: DevicePermissions) -> Caller {
        Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "b", count: 64)), name: "book", pairedAt: Date(),
                                    permissions: permissions))
    }

    func open(_ params: JSONValue?, topic: String = HostService.topic) -> DataOpen {
        DataOpen(service: DataServiceName.host, version: HostService.version, topic: topic, params: params)
    }

    @Test func snapshotsEncodeTheHost1SchemaAndToleratePlatformGaps() throws {
        let snapshot = HostSnapshot(
            cpu: .init(coreCount: 2, aggregatePercent: 25, perCorePercent: [30, 20]),
            memory: .init(totalBytes: 100, usedBytes: 60, freeBytes: 10, activeBytes: 30, wiredBytes: 20, compressedBytes: 10),
            swap: .init(totalBytes: 50, usedBytes: 5), pressure: .warn, load: .init(one: 1.5, five: 1, fifteen: 0.5),
            thermal: .init(state: .serious), uptimeSeconds: 3600, sampledAt: Self.now)
        let json = try BelfryJSON.decoder().decode(JSONValue.self, from: BelfryJSON.encoder().encode(snapshot))
        guard case .object(let top) = json, case .object(let cpu) = top["cpu"], case .object(let memory) = top["memory"] else {
            Issue.record("not an object")
            return
        }
        #expect(Set(top.keys) == ["cpu", "memory", "swap", "pressure", "load", "thermal", "uptimeSeconds", "sampledAt"])
        #expect(Set(cpu.keys) == ["coreCount", "aggregatePercent", "perCorePercent"])
        #expect(Set(memory.keys) == ["totalBytes", "usedBytes", "freeBytes", "activeBytes", "wiredBytes", "compressedBytes"])
        #expect(top["pressure"] == .string("warn"))
        #expect(top["thermal"] == .object(["state": .string("serious")]))
        #expect(top["load"] == .object(["one": .double(1.5), "five": .int(1), "fifteen": .double(0.5)]))
        #expect(top["sampledAt"] == .string("1970-01-12T14:46:40Z"))

        // A Linux-shaped snapshot from a newer server: no swap or thermal, an unknown pressure level,
        // a field this version doesn't know.
        let linux = Data("""
            {"cpu":{"coreCount":4},"memory":{"totalBytes":8,"usedBytes":4,"availableBytes":3,"cachedBytes":2,"buffersBytes":1},
             "pressure":"severe","load":{"one":0,"five":0,"fifteen":0},"uptimeSeconds":5,"sampledAt":"2026-12-09T00:00:00Z",
             "gpu":{"percent":3}}
            """.utf8)
        let decoded = try BelfryJSON.decoder().decode(HostSnapshot.self, from: linux)
        #expect(decoded.cpu == .init(coreCount: 4))
        #expect(decoded.memory.availableBytes == 3 && decoded.memory.cachedBytes == 2 && decoded.memory.buffersBytes == 1)
        #expect(decoded.pressure == .other("severe"))
        #expect(decoded.swap == nil && decoded.thermal == nil)
    }

    @Test func cpuIsPercentOfTheChangeSinceThePreviousReading() throws {
        let reader = FakeHostReader([
            FakeHostReader.reading([(100, 50, 1000, 0), (10, 10, 500, 5)]),
            FakeHostReader.reading([(130, 50, 1070, 0), (10, 20, 580, 15)]),
            // Core 0's user counter wraps at 32 bits.
            FakeHostReader.reading([(UInt64(UInt32.max) - 9, 50, 1070, 0), (10, 20, 580, 15)]),
            FakeHostReader.reading([(40, 50, 1120, 0), (10, 20, 680, 15)]),
            // A core came online: no CPU for one snapshot, then it resumes.
            FakeHostReader.reading([(40, 50, 1120, 0), (10, 20, 680, 15), (0, 0, 0, 0)]),
            FakeHostReader.reading([(40, 50, 1220, 0), (10, 20, 780, 15), (100, 0, 0, 0)]),
            FakeHostReader.reading(nil, cores: 3),
        ])
        let meter = HostMeter(reader: reader)

        let first = try meter.sample(at: Self.now)
        #expect(first.cpu == .init(coreCount: 2))
        #expect(first.uptimeSeconds == 3600 && first.sampledAt == Self.now)
        #expect(first.memory.wiredBytes == 2 << 30 && first.thermal?.state == .fair && first.pressure == .normal)

        // Core 0: 30 busy of 100. Core 1: 10 system + 10 nice of 100. All: 50 of 200.
        #expect(try meter.sample(at: Self.now).cpu == .init(coreCount: 2, aggregatePercent: 25, perCorePercent: [30, 20]))
        _ = try meter.sample(at: Self.now)
        // Core 0: 50 user ticks across the wrap, 50 idle. Core 1 idle.
        #expect(try meter.sample(at: Self.now).cpu == .init(coreCount: 2, aggregatePercent: 25, perCorePercent: [50, 0]))
        #expect(try meter.sample(at: Self.now).cpu == .init(coreCount: 3))
        #expect(try meter.sample(at: Self.now).cpu == .init(coreCount: 3, aggregatePercent: 33.3, perCorePercent: [0, 0, 100]))
        #expect(try meter.sample(at: Self.now).cpu == .init(coreCount: 3))
    }

    @Test func subscribeChecksTheTopicAndTheInterval() async throws {
        let service = HostDataService(reader: FakeHostReader([FakeHostReader.reading(nil)]), now: { Self.now })
        let owner = caller(.controlOwn)

        let plan = try await service.subscribe(open(nil), for: owner)
        #expect(plan.interval == .seconds(1))
        #expect(plan.source == "host")
        #expect(plan.opened == DataOpened(service: "host", version: 1, groups: ["memory.wired", "thermal"]))
        #expect(try await service.subscribe(open(.object(["interval": .int(60)])), for: owner).interval == .seconds(60))
        #expect(try await service.subscribe(open(.object(["interval": .double(2.5)])), for: owner).interval == .milliseconds(2500))
        let snapshot = try BelfryJSON.decoder().decode(HostSnapshot.self, from: try await plan.sample())
        #expect(snapshot.cpu.coreCount == 2 && snapshot.sampledAt == Self.now)

        for params: JSONValue in [.object(["interval": .double(0.5)]), .object(["interval": .int(61)]),
                                  .object(["interval": .string("1")]), .string("fast")] {
            do {
                _ = try await service.subscribe(open(params), for: owner)
                Issue.record("\(params) should be refused")
            } catch {
                #expect(error.code == .badParams)
            }
        }
        do {
            _ = try await service.subscribe(open(nil, topic: "list"), for: owner)
            Issue.record("an unknown topic should be refused")
        } catch {
            #expect(error.code == .unknownRequest)
        }
    }

    @Test func controlOwnAndObserversAreOfferedItOthersAreNot() {
        let service = HostDataService(reader: FakeHostReader([]))
        #expect(service.capability.description == "host/1")
        #expect(service.isOffered(to: caller(.controlOwn)))
        #expect(service.isOffered(to: caller(.observeOthers)))
        #expect(service.isOffered(to: caller(.observeLocal)))
        #expect(service.isPermitted(caller(.observeOthers), topic: HostService.topic))
        #expect(!service.isOffered(to: caller(.mcp)))
        #expect(!service.isOffered(to: caller([])))
    }

    @Test func aFailedReadEndsTheSubscription() async throws {
        let service = HostDataService(reader: FakeHostReader([]))
        let plan = try await service.subscribe(open(nil), for: caller(.controlOwn))
        await #expect(throws: HostReaderError(call: "fake", code: 1)) { _ = try await plan.sample() }
    }

    @Test func theDarwinReaderReadsThisMacInProcess() throws {
        let reader = DarwinHostReader()
        let reading = try reader.read()
        #expect(reading.coreCount == ProcessInfo.processInfo.processorCount)
        #expect(reading.cpuTicks?.count == reading.coreCount)
        #expect(reading.memory.totalBytes == ProcessInfo.processInfo.physicalMemory)
        #expect(reading.memory.usedBytes > 0 && reading.memory.usedBytes <= reading.memory.totalBytes)
        #expect(reading.memory.wiredBytes != nil && reading.memory.compressedBytes != nil && reading.memory.availableBytes == nil)
        #expect(reading.load.one >= 0 && reading.load.fifteen >= 0)
        #expect(reading.bootedAt < Date())
        #expect(reading.thermal?.state != nil)
        #expect(reader.groups.contains(HostService.Group.thermal))

        let meter = HostMeter(reader: reader)
        _ = try meter.sample(at: Date())
        let second = try meter.sample(at: Date())
        let aggregate = try #require(second.cpu.aggregatePercent)
        #expect((0...100).contains(aggregate))
        #expect(second.cpu.perCorePercent?.count == second.cpu.coreCount)
        #expect(second.uptimeSeconds > 0)
    }

    @Test func belfryHostServesHost1AndProcesses1() {
        #expect(BelfryHost.dataServices(readsSystemLog: false).map(\.capability.description) == ["host/1", "processes/1", "files/1", "git/1", "volumes/1"])
        #expect(BelfryHost.dataServices(readsSystemLog: true).map(\.capability.description)
            == ["host/1", "processes/1", "files/1", "git/1", "volumes/1", "logs/1+macos"])
    }
}

/// `host/1` end to end: `BelfryClient` subscribes to a real server over pinned mutual TLS, with
/// a scripted reader and a clock moved by hand.
@Suite(.timeLimit(.minutes(1))) struct HostServiceEndToEndTests {
    let clock = ManualDataClock()
    let reader = FakeHostReader([
        FakeHostReader.reading([(100, 0, 100, 0), (100, 0, 100, 0)]),
        FakeHostReader.reading([(150, 0, 150, 0), (110, 0, 190, 0)]),
        FakeHostReader.reading([(250, 0, 150, 0), (110, 0, 290, 0)]),
        FakeHostReader.reading([(250, 0, 250, 0), (210, 0, 290, 0)]),
    ])

    func makeHub() -> DataHub {
        DataHub(services: [HostDataService(reader: reader, now: { HostServiceTests.now })], clock: clock, epoch: "epoch-1")
    }

    @Test func aPairedDeviceSubscribesPausesAndKeepsTheCPUBaseline() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let hub = makeHub()
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            #expect(try await client.info().capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, "host/1"])
            let connection = try await client.dataConnection()
            #expect(connection.capabilities == [DataCapability(name: "host", major: 1)])

            let subscription = try await connection.subscribe(service: DataServiceName.host, version: HostService.version,
                                                              topic: HostService.topic, params: HostParams(), as: HostSnapshot.self)
            #expect(subscription.opened.groups == ["memory.wired", "thermal"])
            var updates = subscription.makeAsyncIterator()
            let first = try #require(try await updates.next())
            #expect(first.seq == 1 && first.epoch == "epoch-1")
            #expect(first.value.cpu == .init(coreCount: 2))
            #expect(first.value.load == .init(one: 1.5, five: 1.25, fifteen: 1))
            #expect(first.value.uptimeSeconds == 3600)

            #expect(await clock.sleepers(where: { $0 == [.seconds(1)] }) == [.seconds(1)])
            clock.advance(by: .seconds(1))
            let second = try #require(try await updates.next())
            #expect(second.seq == 2)
            #expect(second.value.cpu == .init(coreCount: 2, aggregatePercent: 30, perCorePercent: [50, 10]))

            await subscription.pause()
            // Frames are handled in order, so once this is answered the pause has landed.
            #expect(await refusedRequest(subscription) == .unknownRequest)
            _ = await clock.sleepers(where: { $0.isEmpty })
            clock.advance(by: .seconds(30))
            #expect(reader.reads == 2)

            await subscription.resume()
            let resumed = try #require(try await updates.next())
            #expect(resumed.seq == 3)
            #expect(resumed.value.cpu == .init(coreCount: 2, aggregatePercent: 50, perCorePercent: [100, 0]))
            await subscription.close()

            // A new subscription after every one closed still has the meter's baseline.
            let again = try await connection.subscribe(service: DataServiceName.host, version: HostService.version,
                                                       topic: HostService.topic, params: HostParams(interval: 5), as: HostSnapshot.self)
            var againUpdates = again.makeAsyncIterator()
            #expect(try await againUpdates.next()?.value.cpu == .init(coreCount: 2, aggregatePercent: 50, perCorePercent: [0, 100]))
            connection.close()
        }
    }

    @Test func anObserverGetsTheSameHostAggregates() async throws {
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers], dataHub: makeHub()) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities == ["host/1"])
            let subscription = try await connection.subscribe(service: DataServiceName.host, version: HostService.version,
                                                              topic: HostService.topic, params: HostParams(interval: 60),
                                                              as: HostSnapshot.self)
            var updates = subscription.makeAsyncIterator()
            let first = try #require(try await updates.next())
            #expect(first.value.memory.totalBytes == 16 << 30 && first.value.swap?.usedBytes == 1 << 20)
            #expect(first.value.thermal?.state == .fair)
            connection.close()
        }
    }

    @Test func badParamsAreRefusedOverTheWire() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: makeHub()) { server in
            let connection = try await server.client(book).dataConnection()
            do {
                _ = try await connection.subscribe(service: DataServiceName.host, version: HostService.version,
                                                   topic: HostService.topic, params: HostParams(interval: 0.25), as: HostSnapshot.self)
                Issue.record("an interval under a second should be refused")
            } catch let error as BelfryDataError {
                guard case .refused(let refusal) = error else {
                    Issue.record("unexpected \(error)")
                    return
                }
                #expect(refusal.code == .badParams)
            }
            connection.close()
        }
    }

    func refusedRequest(_ subscription: BelfryDataSubscription<HostSnapshot>) async -> DataErrorCode? {
        do {
            _ = try await subscription.request(DataRequest(name: "nothing"))
        } catch let BelfryDataError.requestFailed(error) {
            return error.code
        } catch {}
        return nil
    }
}
#endif
