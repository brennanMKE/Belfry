// ProcessesServiceTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization
import Testing

/// A `ProcessReader` that returns scripted readings in order and then repeats the last.
final class FakeProcessReader: ProcessReader {
    /// What `identities`, `inspect` and `openFiles` answer; tests change it between samples.
    struct World: Sendable {
        var identities: [ProcessIdentity] = []
        var details: [Int32: ProcessLookup<ProcessDetailReading>] = [:]
        var files: [Int32: ProcessLookup<ProcessOpenFiles>] = [:]
        var identityReads = 0
    }

    private let state: Mutex<(readings: [ProcessTableReading], reads: Int, limits: [Int])>
    let world = Mutex(World())
    let groups: [String]
    var detailGroups: [String] { groups + [ProcessesService.Group.commandLine, ProcessesService.Group.threads] }
    var memoryMetric: ProcessMemoryMetric { .physFootprint }

    func identities() throws -> [ProcessIdentity] {
        world.withLock { world in
            world.identityReads += 1
            return world.identities
        }
    }

    func inspect(_ pid: Int32) -> ProcessLookup<ProcessDetailReading> {
        world.withLock { $0.details[pid] ?? .notFound }
    }

    func openFiles(of pid: Int32, limit: Int) -> ProcessLookup<ProcessOpenFiles> {
        world.withLock { $0.files[pid] ?? .notFound }
    }

    func update(_ change: (inout World) -> Void) {
        world.withLock { change(&$0) }
    }

    /// A process of the user at `seconds` of uptime that has used `cpu` seconds.
    static func detail(_ pid: Int32, at seconds: Double, cpu: Double, name: String? = nil,
                       started: Date = FakeProcessReader.started) -> ProcessLookup<ProcessDetailReading> {
        .found(ProcessDetailReading(pid: pid, name: name ?? "p\(pid)", path: "/bin/p\(pid)", startedAt: started,
                                    uptimeNanoseconds: UInt64(seconds * 1e9), cpuNanoseconds: UInt64(cpu * 1e9),
                                    memoryBytes: UInt64(pid) << 20, commandLine: "p\(pid) --flag", threadCount: 3))
    }

    init(_ readings: [ProcessTableReading], groups: [String] = [ProcessesService.Group.cpu, ProcessesService.Group.memory]) {
        state = Mutex((readings, 0, []))
        self.groups = groups
    }

    var reads: Int { state.withLock { $0.reads } }
    var limits: [Int] { state.withLock { $0.limits } }

    func read(limit: Int) throws -> ProcessTableReading {
        try state.withLock { state in
            state.reads += 1
            state.limits.append(limit)
            guard let first = state.readings.first else { throw ProcessReaderError(call: "fake", code: 1) }
            if state.readings.count > 1 { state.readings.removeFirst() }
            return first
        }
    }

    static let started = Date(timeIntervalSince1970: 1_000_000)

    /// A table at `seconds` of uptime with processes given as (pid, CPU seconds).
    static func table(at seconds: Double, _ processes: [(Int32, Double?)], total: Int? = nil) -> ProcessTableReading {
        ProcessTableReading(
            uptimeNanoseconds: UInt64(seconds * 1e9),
            processes: processes.map {
                ProcessReading(pid: $0.0, name: "p\($0.0)", path: "/bin/p\($0.0)", startedAt: started,
                               cpuNanoseconds: $0.1.map { UInt64($0 * 1e9) }, memoryBytes: UInt64($0.0) << 20)
            },
            totalCount: total ?? processes.count)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ProcessesServiceTests {
    static let now = Date(timeIntervalSince1970: 1_003_600)

    func caller(_ permissions: DevicePermissions) -> Caller {
        Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "c", count: 64)), name: "book", pairedAt: Date(),
                                    permissions: permissions))
    }

    func open(_ params: JSONValue?, topic: String = ProcessesService.listTopic) -> DataOpen {
        DataOpen(service: DataServiceName.processes, version: ProcessesService.version, topic: topic, params: params)
    }

    @Test func snapshotsEncodeTheProcesses1ListSchemaWithNoCommandLines() throws {
        let snapshot = ProcessListSnapshot(processes: [
            ProcessListRow(pid: 7, name: "zsh", path: "/bin/zsh", cpuPercent: 150.5, memoryBytes: 4096, startedAt: Self.now),
            ProcessListRow(pid: 9, name: "login", startedAt: Self.now),
        ], totalCount: 2, sampledAt: Self.now)
        let json = try BelfryJSON.decoder().decode(JSONValue.self, from: BelfryJSON.encoder().encode(snapshot))
        guard case .object(let top) = json, case .array(let rows) = top["processes"], rows.count == 2,
              case .object(let full) = rows[0], case .object(let bare) = rows[1] else {
            Issue.record("not the list shape")
            return
        }
        #expect(Set(top.keys) == ["processes", "totalCount", "sampledAt"])
        #expect(Set(full.keys) == ["pid", "name", "path", "cpuPercent", "memoryBytes", "startedAt"])
        #expect(Set(bare.keys) == ["pid", "name", "startedAt"])
        #expect(full["cpuPercent"] == .double(150.5))
        #expect(full["startedAt"] == .string("1970-01-12T14:46:40Z"))

        // A Linux-shaped row from a newer server: no path, a field this version doesn't know.
        let linux = Data("""
            {"processes":[{"pid":1,"name":"bash","memoryBytes":10,"startedAt":"2026-12-09T00:00:00Z","pss":true}],
             "totalCount":5000,"sampledAt":"2026-12-09T00:00:01Z","memoryMetric":"pss"}
            """.utf8)
        let decoded = try BelfryJSON.decoder().decode(ProcessListSnapshot.self, from: linux)
        #expect(decoded.totalCount == 5000)
        #expect(decoded.processes == [ProcessListRow(pid: 1, name: "bash", memoryBytes: 10,
                                                     startedAt: Date(timeIntervalSince1970: 1_796_774_400))])

        // A full list with ordinary paths fits one message.
        let full4000 = ProcessListSnapshot(processes: (1...Int32(ProcessesService.maxListCount)).map {
            ProcessListRow(pid: $0 + 90_000, name: "Google Chrome Helper (Renderer)",
                           path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/x",
                           cpuPercent: 123.4, memoryBytes: 1 << 34, startedAt: Self.now)
        }, totalCount: ProcessesService.maxListCount, sampledAt: Self.now)
        #expect(try BelfryJSON.encoder().encode(full4000).count < DataLimits.standard.maxMessageBytes)
    }

    @Test func cpuIsPercentOfOneCoreOverTheInterval() throws {
        let reborn = FakeProcessReader.started.addingTimeInterval(5)
        func table(at seconds: Double, _ processes: [(Int32, Double?)], reused: Double) -> ProcessTableReading {
            var table = FakeProcessReader.table(at: seconds, processes)
            table.processes.append(ProcessReading(pid: 30, name: "new", startedAt: reborn, cpuNanoseconds: UInt64(reused * 1e9)))
            return table
        }
        let reader = FakeProcessReader([
            FakeProcessReader.table(at: 1, [(30, 1), (10, 1), (20, 2)]),
            // 2 s later: pid 10 used 3 s of CPU (150 %), 20 used 0.5 s (25 %), 30 none.
            FakeProcessReader.table(at: 3, [(10, 4), (20, 2.5), (30, 1)]),
            // Pid 30 is a new process with the old pid, 40 is new, 20's CPU time can't be read.
            table(at: 4, [(10, 4.5), (20, nil), (40, 0)], reused: 0.5),
            // No time passed: no percentages.
            table(at: 4, [(10, 4.6), (40, 0.001)], reused: 0.6),
            table(at: 5, [(10, 4.85), (40, 0.002)], reused: 1.1),
        ])
        let meter = ProcessMeter(reader: reader)

        let first = try meter.sample(at: Self.now)
        #expect(first.processes.map(\.pid) == [10, 20, 30])
        #expect(first.processes.allSatisfy { $0.cpuPercent == nil })
        #expect(first.processes[0] == ProcessListRow(pid: 10, name: "p10", path: "/bin/p10", memoryBytes: 10 << 20,
                                                     startedAt: FakeProcessReader.started))
        #expect(first.sampledAt == Self.now && first.totalCount == 3)

        #expect(try meter.sample(at: Self.now).processes.map(\.cpuPercent) == [150, 25, 0])
        let third = try meter.sample(at: Self.now)
        #expect(third.processes.map(\.pid) == [10, 20, 30, 40])
        #expect(third.processes.map(\.cpuPercent) == [50, nil, nil, nil])
        #expect(third.processes[2].startedAt == reborn)
        #expect(try meter.sample(at: Self.now).processes.allSatisfy { $0.cpuPercent == nil })
        #expect(try meter.sample(at: Self.now).processes.map(\.cpuPercent) == [25, 50, 0.1])
        #expect(reader.limits == Array(repeating: ProcessesService.maxListCount, count: 5))
    }

    @Test func theListIsCappedToTheLowestPidsAndCountsTheRest() throws {
        let reader = FakeProcessReader([FakeProcessReader.table(at: 1, [(5, 1), (3, 1), (9, 1)], total: 7)])
        let snapshot = try ProcessMeter(reader: reader, limit: 2).sample(at: Self.now)
        #expect(snapshot.processes.map(\.pid) == [3, 5])
        #expect(snapshot.totalCount == 7)
        #expect(reader.limits == [2])
    }

    @Test func subscribeChecksTheTopicAndTheInterval() async throws {
        let reader = FakeProcessReader([FakeProcessReader.table(at: 1, [(4, 1)])])
        let service = ProcessesDataService(reader: reader, now: { Self.now })
        let owner = caller(.controlOwn)

        let plan = try await service.subscribe(open(nil), for: owner)
        #expect(plan.interval == .seconds(1))
        #expect(plan.source == "processes")
        #expect(plan.opened == DataOpened(service: "processes", version: 1, groups: ["cpu", "memory"]))
        #expect(try await service.subscribe(open(.object(["interval": .int(60)])), for: owner).interval == .seconds(60))
        #expect(try await service.subscribe(open(.object(["interval": .double(2.5)])), for: owner).interval == .milliseconds(2500))
        let snapshot = try BelfryJSON.decoder().decode(ProcessListSnapshot.self, from: try await plan.sample())
        #expect(snapshot.processes.map(\.pid) == [4] && snapshot.sampledAt == Self.now)

        for params: JSONValue in [.object(["interval": .double(0.5)]), .object(["interval": .int(61)]),
                                  .object(["interval": .string("1")]), .string("fast")] {
            do {
                _ = try await service.subscribe(open(params), for: owner)
                Issue.record("\(params) should be refused")
            } catch {
                #expect(error.code == .badParams)
            }
        }
        for topic in ["metrics", "processes", ""] {
            do {
                _ = try await service.subscribe(open(nil, topic: topic), for: owner)
                Issue.record("topic \(topic) should be refused")
            } catch {
                #expect(error.code == .unknownRequest)
            }
        }
    }

    @Test func onlyControlOwnIsOfferedIt() {
        let service = ProcessesDataService(reader: FakeProcessReader([]))
        #expect(service.capability.description == "processes/1")
        #expect(service.isOffered(to: caller(.controlOwn)))
        #expect(service.isPermitted(caller(.controlOwn), topic: ProcessesService.listTopic))
        for permissions: DevicePermissions in [.observeOthers, .observeLocal, [.observeOthers, .observeLocal], .mcp, []] {
            #expect(!service.isOffered(to: caller(permissions)))
            #expect(!service.isPermitted(caller(permissions), topic: ProcessesService.listTopic))
        }
    }

    @Test func aFailedReadEndsTheSubscription() async throws {
        let service = ProcessesDataService(reader: FakeProcessReader([]))
        let plan = try await service.subscribe(open(nil), for: caller(.controlOwn))
        await #expect(throws: ProcessReaderError(call: "fake", code: 1)) { _ = try await plan.sample() }
    }

    @Test func theDarwinReaderListsThisUsersProcessesInProcess() throws {
        let reader = DarwinProcessReader()
        #expect(reader.uid == geteuid())
        #expect(reader.groups == ["path", "cpu", "memory"])
        let before = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let reading = try reader.read(limit: ProcessesService.maxListCount)
        let after = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)

        let pids = reading.processes.map(\.pid)
        #expect(pids == pids.sorted() && Set(pids).count == pids.count && !pids.contains(0))
        #expect(reading.totalCount >= reading.processes.count)
        let me = try #require(reading.processes.first { $0.pid == getpid() })
        #expect(!me.name.isEmpty)
        #expect(me.path?.isEmpty == false)
        #expect(me.startedAt <= Date() && me.startedAt > Date(timeIntervalSinceNow: -86_400))
        #expect((me.memoryBytes ?? 0) > 0)
        // CPU time is Mach time converted to nanoseconds, not raw ticks (41.67 times too small on Apple silicon).
        let cpu = try #require(me.cpuNanoseconds)
        #expect(Double(cpu) >= Double(before) * 0.8 && Double(cpu) <= Double(after) * 1.2 + 10_000_000)
        #expect(reading.processes.allSatisfy { !$0.name.isEmpty })

        let one = try reader.read(limit: 1)
        #expect(one.processes.count == 1 && one.processes.first?.pid == pids.first)
        #expect(one.totalCount >= 1)
        #expect(try !DarwinProcessReader(uid: geteuid() &+ 1).read(limit: 100).processes.contains { $0.pid == getpid() })

        let meter = ProcessMeter(reader: reader)
        _ = try meter.sample(at: Date())
        let second = try meter.sample(at: Date())
        let mine = try #require(second.processes.first { $0.pid == getpid() })
        #expect((mine.cpuPercent ?? -1) >= 0)
    }

    @Test func timebaseConvertsMachTimeToNanoseconds() {
        #expect(DarwinProcessReader.Timebase(numer: 125, denom: 3).nanoseconds(24_000_000) == 1_000_000_000)
        #expect(DarwinProcessReader.Timebase(numer: 1, denom: 1).nanoseconds(42) == 42)
    }
}

/// `processes/1` end to end: `BelfryClient` subscribes to a real server over pinned mutual TLS,
/// beside `host/1`, with scripted readers and a clock moved by hand.
@Suite(.timeLimit(.minutes(1))) struct ProcessesServiceEndToEndTests {
    let clock = ManualDataClock()
    let reader = FakeProcessReader([
        FakeProcessReader.table(at: 10, [(100, 1), (200, 2)], total: 2),
        FakeProcessReader.table(at: 11, [(100, 1.5), (200, 2), (300, 0)], total: 3),
        FakeProcessReader.table(at: 41, [(100, 31.5), (300, 15)], total: 2),
    ])

    func makeHub() -> DataHub {
        DataHub(services: [HostDataService(reader: FakeHostReader([FakeHostReader.reading(nil)]), now: { ProcessesServiceTests.now }),
                           ProcessesDataService(reader: reader, now: { ProcessesServiceTests.now })],
                clock: clock, epoch: "epoch-2")
    }

    func subscribe(_ connection: BelfryDataConnection, interval: Double? = nil) async throws
        -> BelfryDataSubscription<ProcessListSnapshot> {
        try await connection.subscribe(service: DataServiceName.processes, version: ProcessesService.version,
                                       topic: ProcessesService.listTopic, params: ProcessListParams(interval: interval),
                                       as: ProcessListSnapshot.self)
    }

    @Test func aPairedDeviceSubscribesPausesAndKeepsTheCPUBaseline() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: makeHub()) { server in
            let client = server.client(book)
            #expect(try await client.info().capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, "host/1", "processes/1"])
            let connection = try await client.dataConnection()
            #expect(connection.hello.capabilities == ["host/1", "processes/1"])

            let subscription = try await subscribe(connection)
            #expect(subscription.opened.groups == ["cpu", "memory"])
            var updates = subscription.makeAsyncIterator()
            let first = try #require(try await updates.next())
            #expect(first.seq == 1 && first.epoch == "epoch-2")
            #expect(first.value.processes.map(\.pid) == [100, 200])
            #expect(first.value.processes.allSatisfy { $0.cpuPercent == nil })
            #expect(first.value.processes[0].path == "/bin/p100" && first.value.processes[0].memoryBytes == 100 << 20)

            #expect(await clock.sleepers(where: { $0 == [.seconds(1)] }) == [.seconds(1)])
            clock.advance(by: .seconds(1))
            let second = try #require(try await updates.next())
            #expect(second.seq == 2 && second.value.totalCount == 3)
            #expect(second.value.processes.map(\.cpuPercent) == [50, 0, nil])

            await subscription.pause()
            #expect(await refusedRequest(subscription) == .unknownRequest)
            _ = await clock.sleepers(where: { $0.isEmpty })
            clock.advance(by: .seconds(30))
            #expect(reader.reads == 2)

            await subscription.resume()
            let resumed = try #require(try await updates.next())
            #expect(resumed.seq == 3)
            // 30 s of CPU over 30 s for pid 100, 15 s for 300 (first seen at 0); 200 has exited.
            #expect(resumed.value.processes.map(\.pid) == [100, 300])
            #expect(resumed.value.processes.map(\.cpuPercent) == [100, 50])
            connection.close()
        }
    }

    @Test func observersGetHostButNoProcessList() async throws {
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers, .observeLocal],
                                      dataHub: makeHub()) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities == ["host/1"])
            do {
                _ = try await subscribe(connection)
                Issue.record("an observer should not get the process list")
            } catch let error as BelfryDataError {
                guard case .refused(let refusal) = error else {
                    Issue.record("unexpected \(error)")
                    return
                }
                #expect(refusal.code == .notPermitted)
            }
            #expect(reader.reads == 0)
            let host = try await connection.subscribe(service: DataServiceName.host, version: HostService.version,
                                                      topic: HostService.topic, params: HostParams(), as: HostSnapshot.self)
            var updates = host.makeAsyncIterator()
            #expect(try await updates.next()?.value.cpu.coreCount == 2)
            connection.close()
        }
    }

    @Test func badParamsAndTopicsAreRefusedOverTheWire() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: makeHub()) { server in
            let connection = try await server.client(book).dataConnection()
            #expect(await refusal { _ = try await subscribe(connection, interval: 0.5) } == .badParams)
            #expect(await refusal { _ = try await subscribe(connection, interval: 120) } == .badParams)
            #expect(await refusal {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.processes, version: 1, topic: "list",
                                                            params: .object(["interval": .string("soon")])))
            } == .badParams)
            #expect(await refusal {
                _ = try await connection.subscribe(DataOpen(service: DataServiceName.processes, version: 1, topic: "everything",
                                                            params: nil))
            } == .unknownRequest)
            #expect(reader.reads == 0)
            connection.close()
        }
    }

    func refusal(_ body: () async throws -> Void) async -> DataErrorCode? {
        do {
            try await body()
        } catch let BelfryDataError.refused(error) {
            return error.code
        } catch {}
        return nil
    }

    func refusedRequest(_ subscription: BelfryDataSubscription<ProcessListSnapshot>) async -> DataErrorCode? {
        do {
            _ = try await subscription.request(DataRequest(name: "nothing"))
        } catch let BelfryDataError.requestFailed(error) {
            return error.code
        } catch {}
        return nil
    }
}
#endif
