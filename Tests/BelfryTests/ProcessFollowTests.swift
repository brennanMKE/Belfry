// ProcessFollowTests.swift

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
import Testing

/// `processes/1` `process`: following a pid, a name or a terminal's foreground process, and the
/// `openFiles` and `children` requests.
@Suite(.timeLimit(.minutes(1))) struct ProcessFollowTests {
    static let now = ProcessesServiceTests.now
    static let bookPin = KeyPin(hex: String(repeating: "c", count: 64))
    static let airPin = KeyPin(hex: String(repeating: "d", count: 64))

    func caller(_ permissions: DevicePermissions = .controlOwn, pin: KeyPin = bookPin) -> Caller {
        Caller(device: PairedDevice(pin: pin, name: "book", pairedAt: Date(), permissions: permissions))
    }

    func open(_ target: ProcessTarget, interval: Double? = nil) throws -> DataOpen {
        DataOpen(service: DataServiceName.processes, version: ProcessesService.version, topic: ProcessesService.processTopic,
                 params: try JSONValue(encoding: ProcessParams(target: target, interval: interval)))
    }

    func snapshot(_ plan: DataSubscriptionPlan) async throws -> ProcessSnapshot {
        try BelfryJSON.decoder().decode(ProcessSnapshot.self, from: try await plan.sample())
    }

    func code(_ body: () async throws -> Void) async -> DataErrorCode? {
        do {
            try await body()
        } catch let error as DataError {
            return error.code
        } catch {
            return .other("\(error)")
        }
        return nil
    }

    @Test func targetsAndSnapshotsEncodeTheProcessSchema() throws {
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try BelfryJSON.encoder().encode(value), as: UTF8.self)
        }
        #expect(try json(ProcessTarget.terminal(id: "t1")) == #"{"terminal":{"id":"t1"}}"#)
        #expect(try json(ProcessTarget.pid(42)) == #"{"pid":42}"#)
        #expect(try json(ProcessTarget.name("node")) == #"{"name":"node"}"#)
        for target: ProcessTarget in [.terminal(id: "t1"), .pid(42), .name("node")] {
            #expect(try BelfryJSON.decoder().decode(ProcessTarget.self, from: BelfryJSON.encoder().encode(target)) == target)
        }
        for bad in [#"{}"#, #"{"pid":1,"name":"x"}"#, #"{"terminal":"t1"}"#, #"{"other":1}"#] {
            #expect(throws: (any Error).self) { try BelfryJSON.decoder().decode(ProcessTarget.self, from: Data(bad.utf8)) }
        }

        let detail = ProcessDetail(pid: 7, name: "zsh", path: "/bin/zsh", cpuPercent: 12.5, memoryBytes: 4096, startedAt: Self.now,
                                   commandLine: "-zsh", memoryMetric: .physFootprint, residentBytes: 8192, threadCount: 1,
                                   openFileCount: 9)
        let running = try JSONValue(encoding: ProcessSnapshot(runState: .running, pid: 7, process: detail, lastSeenAt: Self.now,
                                                              sampledAt: Self.now))
        guard case .object(let top) = running, case .object(let process) = top["process"] else {
            Issue.record("not the process shape")
            return
        }
        #expect(Set(top.keys) == ["runState", "pid", "process", "lastSeenAt", "sampledAt"])
        #expect(top["runState"] == .string("running"))
        #expect(Set(process.keys) == ["pid", "name", "path", "cpuPercent", "memoryBytes", "startedAt", "commandLine",
                                      "memoryMetric", "residentBytes", "threadCount", "openFileCount"])
        #expect(process["memoryMetric"] == .string("physFootprint"))
        let denied = try JSONValue(encoding: ProcessSnapshot(runState: .permissionDenied, pid: 1, sampledAt: Self.now))
        #expect(denied == .object(["runState": .string("permissionDenied"), "pid": .int(1),
                                   "sampledAt": .string("1970-01-12T14:46:40Z")]))

        // A newer server's state and metric decode as themselves.
        let newer = try BelfryJSON.decoder().decode(ProcessSnapshot.self, from: Data("""
            {"runState":"stopped","sampledAt":"2026-12-09T00:00:00Z","process":{"pid":1,"name":"a",
             "startedAt":"2026-12-09T00:00:00Z","memoryMetric":"uss","gpu":1}}
            """.utf8))
        #expect(newer.runState.rawValue == "stopped" && newer.process?.memoryMetric.rawValue == "uss")

        let files = try JSONValue(encoding: ProcessOpenFiles(files: [ProcessOpenFile(fd: 3, kind: .file, path: "/tmp/a"),
                                                                     ProcessOpenFile(fd: 4, kind: .pipe)], totalCount: 2))
        #expect(files == .object(["files": .array([.object(["fd": .int(3), "kind": .string("file"), "path": .string("/tmp/a")]),
                                                   .object(["fd": .int(4), "kind": .string("pipe")])]),
                                  "totalCount": .int(2)]))
    }

    @Test func commandLinesAreCutOnACharacterBoundary() {
        #expect(ProcessDetailReading.commandLine(["ls", "-l"]) == ("ls -l", false))
        let long = ProcessDetailReading.commandLine(["echo", String(repeating: "é", count: 3000)])
        #expect(long.truncated && long.commandLine.utf8.count <= ProcessesService.maxCommandLineBytes)
        #expect(long.commandLine.utf8.count >= ProcessesService.maxCommandLineBytes - 1)
        #expect(long.commandLine.hasPrefix("echo éé") && !long.commandLine.contains("\u{FFFD}"))
        let exact = ProcessDetailReading.commandLine([String(repeating: "a", count: 4096)])
        #expect(!exact.truncated)
    }

    @Test func aPidIsFollowedUntilItExitsAndThenStaysExited() async throws {
        let reader = FakeProcessReader([])
        reader.update { $0.details[42] = FakeProcessReader.detail(42, at: 1, cpu: 1) }
        let service = ProcessesDataService(reader: reader, now: { Self.now })
        let plan = try await service.subscribe(try open(.pid(42), interval: 2), for: caller())
        #expect(plan.interval == .seconds(2))
        #expect(plan.opened == DataOpened(service: "processes", version: 1, groups: ["cpu", "memory", "commandLine", "threads"]))

        let first = try await snapshot(plan)
        #expect(first.runState == .running && first.pid == 42 && first.lastSeenAt == Self.now)
        #expect(first.process == ProcessDetail(pid: 42, name: "p42", path: "/bin/p42", memoryBytes: 42 << 20,
                                               startedAt: FakeProcessReader.started, commandLine: "p42 --flag",
                                               memoryMetric: .physFootprint, threadCount: 3))

        reader.update { $0.details[42] = FakeProcessReader.detail(42, at: 3, cpu: 2) }
        #expect(try await snapshot(plan).process?.cpuPercent == 50)

        reader.update { $0.details[42] = .notFound }
        let exited = try await snapshot(plan)
        #expect(exited.runState == .exited && exited.pid == 42)
        #expect(exited.process?.cpuPercent == 50 && exited.lastSeenAt == Self.now)
        #expect(await code { _ = try await service.request(DataRequest(name: "openFiles"), on: try open(.pid(42)), for: caller()) }
            == .notFound)

        // The pid comes back as another process: still exited, still the old reading.
        reader.update { $0.details[42] = FakeProcessReader.detail(42, at: 5, cpu: 0, started: Self.now) }
        let reused = try await snapshot(plan)
        #expect(reused.runState == .exited && reused.process?.startedAt == FakeProcessReader.started)

        // Reuse while held is an exit too, and another user's pid is only a pid.
        reader.update {
            $0.details[50] = FakeProcessReader.detail(50, at: 1, cpu: 0)
            $0.details[1] = .permissionDenied
        }
        let fifty = try await service.subscribe(try open(.pid(50)), for: caller())
        #expect(try await snapshot(fifty).runState == .running)
        reader.update { $0.details[50] = FakeProcessReader.detail(50, at: 2, cpu: 0, started: Self.now) }
        #expect(try await snapshot(fifty).runState == .exited)
        let root = try await service.subscribe(try open(.pid(1)), for: caller())
        #expect(try await snapshot(root) == ProcessSnapshot(runState: .permissionDenied, pid: 1, sampledAt: Self.now))
        #expect(try await snapshot(root).runState == .permissionDenied)
        #expect(await code { _ = try await service.request(DataRequest(name: "children"), on: try open(.pid(1)), for: caller()) }
            == .notPermitted)
    }

    @Test func aNameFollowsTheLongestRunningMatchAndWaitsForTheNext() async throws {
        let reader = FakeProcessReader([])
        let older = FakeProcessReader.started
        let newer = older.addingTimeInterval(60)
        reader.update {
            $0.identities = [ProcessIdentity(pid: 30, parentPid: 1, name: "node", startedAt: newer),
                             ProcessIdentity(pid: 40, parentPid: 1, name: "node", startedAt: older),
                             ProcessIdentity(pid: 50, parentPid: 1, name: "Node", startedAt: older)]
            $0.details[30] = FakeProcessReader.detail(30, at: 1, cpu: 1, name: "node", started: newer)
            $0.details[40] = FakeProcessReader.detail(40, at: 1, cpu: 1, name: "node", started: older)
        }
        let service = ProcessesDataService(reader: reader, now: { Self.now })
        let plan = try await service.subscribe(try open(.name("node")), for: caller())
        let first = try await snapshot(plan)
        #expect(first.runState == .running && first.pid == 40)
        // While held, the table isn't listed again.
        let reads = reader.world.withLock { $0.identityReads }
        reader.update { $0.details[40] = FakeProcessReader.detail(40, at: 2, cpu: 1.5, name: "node", started: older) }
        #expect(try await snapshot(plan).process?.cpuPercent == 50)
        #expect(reader.world.withLock { $0.identityReads } == reads)

        reader.update {
            $0.identities.removeAll { $0.pid == 40 }
            $0.details[40] = .notFound
            $0.details[30] = FakeProcessReader.detail(30, at: 3, cpu: 2, name: "node", started: newer)
        }
        let next = try await snapshot(plan)
        #expect(next.runState == .running && next.pid == 30 && next.process?.cpuPercent == nil)

        reader.update {
            $0.identities.removeAll { $0.pid == 30 }
            $0.details[30] = .notFound
        }
        let waiting = try await snapshot(plan)
        #expect(waiting.runState == .waiting && waiting.pid == 30 && waiting.process?.pid == 30)
        #expect(await code { _ = try await service.request(DataRequest(name: "openFiles"), on: try open(.name("node")), for: caller()) }
            == .notFound)

        let none = try await service.subscribe(try open(.name("ruby")), for: caller())
        #expect(try await snapshot(none) == ProcessSnapshot(runState: .waiting, sampledAt: Self.now))
    }

    @Test func aTerminalIsFollowedThroughItsForegroundProcess() async throws {
        let provider = EchoProvider()
        let mine = try await provider.create(CreateTerminalRequest(command: "zsh"), for: caller().identity).terminal.id
        let theirs = try await provider.create(CreateTerminalRequest(command: "zsh"), for: caller(pin: Self.airPin).identity).terminal.id
        let reader = FakeProcessReader([])
        reader.update {
            $0.details[42] = FakeProcessReader.detail(42, at: 1, cpu: 1)
            $0.details[43] = FakeProcessReader.detail(43, at: 1, cpu: 1)
            $0.details[0x7fff] = .permissionDenied
        }
        let service = ProcessesDataService(reader: reader, terminals: provider, now: { Self.now })

        await provider.setForegroundPid(mine, 42)
        let plan = try await service.subscribe(try open(.terminal(id: mine)), for: caller())
        #expect(plan.source == "process terminal \(mine)")
        #expect(try await snapshot(plan).pid == 42)
        await provider.setForegroundPid(mine, 43)
        let switched = try await snapshot(plan)
        #expect(switched.runState == .running && switched.pid == 43 && switched.process?.cpuPercent == nil)
        await provider.setForegroundPid(mine, 0x7fff)
        #expect(try await snapshot(plan) == ProcessSnapshot(runState: .permissionDenied, pid: 0x7fff, sampledAt: Self.now))
        await provider.setForegroundPid(mine, nil)
        #expect(try await snapshot(plan) == ProcessSnapshot(runState: .noForeground, sampledAt: Self.now))
        await provider.setForegroundPid(mine, 44)
        #expect(try await snapshot(plan).runState == .noForeground)

        // Only terminals this device may see.
        #expect(await code { _ = try await service.subscribe(try open(.terminal(id: theirs)), for: caller()) } == .notFound)
        #expect(await code { _ = try await service.subscribe(try open(.terminal(id: "t99")), for: caller()) } == .notFound)
        #expect(await code {
            _ = try await service.request(DataRequest(name: "openFiles"), on: try open(.terminal(id: theirs)), for: caller())
        } == .notFound)
        await provider.setForegroundPid(theirs, 42)
        let watcher = caller([.controlOwn, .observeOthers])
        #expect(try await snapshot(try await service.subscribe(try open(.terminal(id: theirs)), for: watcher)).pid == 42)
        let noTerminals = ProcessesDataService(reader: reader, now: { Self.now })
        #expect(await code { _ = try await noTerminals.subscribe(try open(.terminal(id: mine)), for: caller()) } == .notFound)

        try await provider.terminate(mine, by: caller().identity)
        await #expect(throws: DataEnded(reason: .targetEnded, message: "the terminal has ended")) { _ = try await plan.sample() }
        #expect(await code { _ = try await service.subscribe(try open(.terminal(id: mine)), for: caller()) } == .notFound)
    }

    @Test func openFilesAndChildrenAnswerForTheHeldProcess() async throws {
        let reader = FakeProcessReader([])
        let files = ProcessOpenFiles(files: [ProcessOpenFile(fd: 0, kind: .other), ProcessOpenFile(fd: 3, kind: .file, path: "/a")],
                                     totalCount: 2)
        reader.update {
            $0.details[42] = FakeProcessReader.detail(42, at: 1, cpu: 1)
            $0.files[42] = .found(files)
            $0.identities = [ProcessIdentity(pid: 42, parentPid: 1, name: "zsh", startedAt: Self.now),
                             ProcessIdentity(pid: 90, parentPid: 42, name: "vim", startedAt: Self.now),
                             ProcessIdentity(pid: 60, parentPid: 42, name: "make", startedAt: Self.now),
                             ProcessIdentity(pid: 70, parentPid: 60, name: "cc", startedAt: Self.now)]
        }
        let service = ProcessesDataService(reader: reader, now: { Self.now })
        let open = try open(.pid(42))
        let plan = try await service.subscribe(open, for: caller())
        _ = try await snapshot(plan)

        #expect(try await service.request(DataRequest(name: "openFiles"), on: open, for: caller()).decode(ProcessOpenFiles.self) == files)
        let children = try await service.request(DataRequest(name: "children"), on: open, for: caller()).decode(ProcessChildren.self)
        #expect(children == ProcessChildren(children: [ProcessChild(pid: 60, name: "make", startedAt: Self.now),
                                                       ProcessChild(pid: 90, name: "vim", startedAt: Self.now)], totalCount: 2))
        #expect(ProcessIdentity.children(of: 42, in: reader.world.withLock { $0.identities }, limit: 1).children.map(\.pid) == [60])

        #expect(await code { _ = try await service.request(DataRequest(name: "kill"), on: open, for: caller()) } == .unknownRequest)
        let list = DataOpen(service: "processes", version: 1, topic: ProcessesService.listTopic, params: nil)
        #expect(await code { _ = try await service.request(DataRequest(name: "openFiles"), on: list, for: caller()) } == .unknownRequest)
        // A request before any snapshot resolves the target itself.
        let fresh = ProcessesDataService(reader: reader, now: { Self.now })
        #expect(try await fresh.request(DataRequest(name: "openFiles"), on: open, for: caller()).decode(ProcessOpenFiles.self) == files)
    }

    @Test func subscribeChecksTheTarget() async throws {
        let reader = FakeProcessReader([])
        let service = ProcessesDataService(reader: reader, now: { Self.now })
        func refusal(_ params: JSONValue?) async -> DataErrorCode? {
            await code {
                _ = try await service.subscribe(DataOpen(service: "processes", version: 1, topic: "process", params: params),
                                                for: caller())
            }
        }
        #expect(await refusal(nil) == .badParams)
        #expect(await refusal(.object(["interval": .int(1)])) == .badParams)
        #expect(await refusal(.object(["target": .object(["pid": .int(0)])])) == .badParams)
        #expect(await refusal(.object(["target": .object(["name": .string("")])])) == .badParams)
        #expect(await refusal(.object(["target": .object(["name": .string(String(repeating: "n", count: 257))])])) == .badParams)
        #expect(await refusal(.object(["target": .object(["terminal": .object(["id": .string("")])])])) == .badParams)
        #expect(await refusal(.object(["target": .object(["pid": .int(5), "name": .string("x")])])) == .badParams)
        #expect(await refusal(.object(["target": .object(["name": .string("x")]), "interval": .double(0.5)])) == .badParams)
        #expect(await refusal(.object(["target": .object(["pid": .int(5)])])) == .notFound)
        #expect(await refusal(.object(["target": .object(["name": .string("x")]), "interval": .int(60)])) == nil)
        #expect(!service.isPermitted(caller([.observeOthers, .observeLocal]), topic: ProcessesService.processTopic))
    }

    func pinned(_ pid: Int32, startedAt: Date) throws -> DataOpen {
        DataOpen(service: DataServiceName.processes, version: ProcessesService.version, topic: ProcessesService.processTopic,
                 params: try JSONValue(encoding: ProcessParams(target: .pid(pid), startedAt: startedAt)))
    }

    @Test func aStartTimeOnTheWireIsOptionalAndOnlyForAPid() async throws {
        let pinned = ProcessParams(target: .pid(42), interval: 2, startedAt: Self.now)
        #expect(String(decoding: try BelfryJSON.encoder().encode(pinned), as: UTF8.self)
            == #"{"interval":2,"startedAt":"1970-01-12T14:46:40Z","target":{"pid":42}}"#)
        #expect(try BelfryJSON.decoder().decode(ProcessParams.self, from: BelfryJSON.encoder().encode(pinned)) == pinned)
        #expect(String(decoding: try BelfryJSON.encoder().encode(ProcessParams(target: .pid(42))), as: UTF8.self)
            == #"{"target":{"pid":42}}"#)
        let old = try BelfryJSON.decoder().decode(ProcessParams.self, from: Data(#"{"target":{"pid":42},"interval":1}"#.utf8))
        #expect(old == ProcessParams(target: .pid(42), interval: 1) && old.startedAt == nil)

        let service = ProcessesDataService(reader: FakeProcessReader([]), now: { Self.now })
        for target: ProcessTarget in [.name("zsh"), .terminal(id: "t1")] {
            let open = DataOpen(service: "processes", version: 1, topic: "process",
                                params: try JSONValue(encoding: ProcessParams(target: target, startedAt: Self.now)))
            #expect(await code { _ = try await service.subscribe(open, for: caller()) } == .badParams)
            #expect(await code { _ = try await service.request(DataRequest(name: "children"), on: open, for: caller()) }
                == .badParams)
        }
        #expect(await code {
            _ = try await service.subscribe(DataOpen(service: "processes", version: 1, topic: "process",
                                                     params: .object(["target": .object(["pid": .int(42)]),
                                                                      "startedAt": .string("yesterday")])), for: caller())
        } == .badParams)
    }

    @Test func startTimesMatchToTheWholeSecondASentDateKeeps() throws {
        let read = Date(timeIntervalSince1970: 1_765_000_000.999_999)
        struct Row: Codable { var startedAt: Date }
        let sent = try BelfryJSON.decoder().decode(Row.self, from: BelfryJSON.encoder().encode(Row(startedAt: read))).startedAt
        #expect(sent != read && sent == Date(timeIntervalSince1970: 1_765_000_000))
        #expect(ProcessesService.startTimesMatch(sent, read) && ProcessesService.startTimesMatch(read, sent))
        #expect(ProcessesService.startTimesMatch(read, Date(timeIntervalSince1970: 1_765_000_000.000_001)))
        #expect(!ProcessesService.startTimesMatch(sent, Date(timeIntervalSince1970: 1_765_000_001)))
        #expect(!ProcessesService.startTimesMatch(sent, Date(timeIntervalSince1970: 1_764_999_999.999_999)))
        let early = Date(timeIntervalSince1970: -0.25)
        #expect(ProcessesService.startTimesMatch(early, Date(timeIntervalSince1970: -1)))
        #expect(!ProcessesService.startTimesMatch(early, Date(timeIntervalSince1970: 0)))
    }

    @Test func aPidPinnedToItsStartTimeRunsAndAnyOtherProcessIsExited() async throws {
        let reader = FakeProcessReader([])
        let precise = FakeProcessReader.started.addingTimeInterval(0.75)
        reader.update {
            $0.details[42] = FakeProcessReader.detail(42, at: 1, cpu: 1, started: precise)
            $0.details[1] = .permissionDenied
        }
        let service = ProcessesDataService(reader: reader, now: { Self.now })

        // The whole second the list sent matches the reader's sub-second start. Snapshots cross JSON too.
        let same = try await service.subscribe(try pinned(42, startedAt: FakeProcessReader.started), for: caller())
        #expect(same.source == "process pid 42 started 1000000.0")
        let running = try await snapshot(same)
        #expect(running.runState == .running && running.process?.startedAt == FakeProcessReader.started)
        let files = ProcessOpenFiles(files: [], totalCount: 0)
        reader.update { $0.files[42] = .found(files) }
        #expect(try await service.request(DataRequest(name: "openFiles"), on: try pinned(42, startedAt: FakeProcessReader.started),
                                          for: caller()).decode(ProcessOpenFiles.self) == files)

        // Another start time: exited from the first snapshot, with nothing read, and it stays so.
        let reused = try await service.subscribe(try pinned(42, startedAt: Self.now), for: caller())
        #expect(reused.source == "process pid 42 started 1003600.0")
        #expect(try await snapshot(reused) == ProcessSnapshot(runState: .exited, pid: 42, sampledAt: Self.now))
        reader.update { $0.details[42] = FakeProcessReader.detail(42, at: 2, cpu: 1, started: Self.now) }
        #expect(try await snapshot(reused).runState == .exited)
        #expect(await code { _ = try await service.request(DataRequest(name: "openFiles"), on: try pinned(42, startedAt: Self.now),
                                                           for: caller()) } == .notFound)
        // The pinned subscription that matched sees the reuse as an exit too.
        let after = try await snapshot(same)
        #expect(after.runState == .exited && after.process?.startedAt == FakeProcessReader.started)

        // No process, or another user's: opened, and exited rather than refused or denied.
        let gone = try await service.subscribe(try pinned(77, startedAt: Self.now), for: caller())
        #expect(try await snapshot(gone) == ProcessSnapshot(runState: .exited, pid: 77, sampledAt: Self.now))
        let root = try await service.subscribe(try pinned(1, startedAt: Self.now), for: caller())
        #expect(try await snapshot(root) == ProcessSnapshot(runState: .exited, pid: 1, sampledAt: Self.now))
        // Unpinned, both behave as before.
        #expect(await code { _ = try await service.subscribe(try open(.pid(77)), for: caller()) } == .notFound)
        #expect(try await snapshot(try await service.subscribe(try open(.pid(1)), for: caller())).runState == .permissionDenied)
    }

    @Test func thisProcessPinnedToTheStartTimeItsListRowSentIsRunning() async throws {
        let service = ProcessesDataService(reader: DarwinProcessReader())
        let list = try await service.subscribe(DataOpen(service: "processes", version: 1, topic: "list"), for: caller())
        let rows = try BelfryJSON.decoder().decode(ProcessListSnapshot.self, from: try await list.sample())
        let me = try #require(rows.processes.first { $0.pid == getpid() })
        #expect(me.startedAt.timeIntervalSince1970 == me.startedAt.timeIntervalSince1970.rounded(.down))

        let plan = try await service.subscribe(try pinned(getpid(), startedAt: me.startedAt), for: caller())
        let running = try await snapshot(plan)
        #expect(running.runState == .running && running.pid == getpid())
        let read = try #require(running.process?.startedAt)
        #expect(ProcessesService.startTimesMatch(read, me.startedAt))

        let other = try await service.subscribe(try pinned(getpid(), startedAt: me.startedAt.addingTimeInterval(-1)), for: caller())
        #expect(try await snapshot(other).runState == .exited)
    }

    @Test func theDarwinReaderInspectsOneProcessInProcess() throws {
        let reader = DarwinProcessReader()
        #expect(reader.detailGroups == ["path", "cpu", "memory", "commandLine", "resident", "threads", "openFiles", "workingDirectory"])
        #expect(reader.memoryMetric == .physFootprint)

        let path = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-open-\(UUID().uuidString)")
        try Data("x".utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        var ends: [Int32] = [0, 0]
        #expect(pipe(&ends) == 0)
        defer {
            close(ends[0])
            close(ends[1])
        }

        guard case .found(let me) = reader.inspect(getpid()) else {
            Issue.record("can't inspect this process")
            return
        }
        #expect(me.pid == getpid() && !me.name.isEmpty && me.path?.isEmpty == false)
        #expect((me.threadCount ?? 0) >= 1 && (me.residentBytes ?? 0) > 0 && (me.memoryBytes ?? 0) > 0)
        #expect((me.openFileCount ?? 0) >= 5)
        #expect((me.cpuNanoseconds ?? 0) > 0)
        let commandLine = try #require(me.commandLine)
        #expect(commandLine.hasPrefix(CommandLine.arguments[0]))
        // Arguments only: the environment that follows them in KERN_PROCARGS2 is never read.
        if let home = ProcessInfo.processInfo.environment["HOME"] { #expect(!commandLine.contains("HOME=\(home)")) }
        #expect(commandLine.utf8.count <= ProcessesService.maxCommandLineBytes)

        guard case .found(let open) = reader.openFiles(of: getpid(), limit: ProcessesService.maxOpenFiles) else {
            Issue.record("can't list this process's files")
            return
        }
        // Other suites open and close descriptors in this process concurrently, so counts are only
        // compared within one read, never across two.
        #expect(open.files.map(\.fd) == open.files.map(\.fd).sorted())
        #expect(open.files.count == min(open.totalCount, ProcessesService.maxOpenFiles))
        // The kernel's path: /private/var/folders/..., which Foundation spells /var/folders/...
        let file = try #require(open.files.first { $0.fd == handle.fileDescriptor })
        #expect(file.kind == .file && file.path?.hasSuffix(path.path) == true)
        #expect(open.files.first { $0.fd == ends[0] }?.kind == .pipe)
        #expect(open.files.first { $0.fd == ends[1] }?.path == nil)
        guard case .found(let two) = reader.openFiles(of: getpid(), limit: 2) else {
            Issue.record("can't list this process's files")
            return
        }
        #expect(two.files.count == 2 && two.files[0].fd < two.files[1].fd)
        // The file and both pipe ends stay open across this read.
        #expect(two.totalCount >= 3)

        let identities = try reader.identities()
        #expect(identities.first { $0.pid == getpid() }?.parentPid == getppid())
        #expect(identities.allSatisfy { $0.pid > 0 && !$0.name.isEmpty })
        if identities.contains(where: { $0.pid == getppid() }) {
            #expect(ProcessIdentity.children(of: getppid(), in: identities).children.contains { $0.pid == getpid() })
        }

        #expect(reader.inspect(Int32.max) == .notFound)
        #expect(reader.openFiles(of: Int32.max, limit: 10) == .notFound)
        if geteuid() != 0 {
            #expect(reader.inspect(1) == .permissionDenied)
            #expect(reader.openFiles(of: 1, limit: 10) == .permissionDenied)
            #expect(DarwinProcessReader(uid: geteuid() &+ 1).inspect(getpid()) == .permissionDenied)
        }
    }
}

/// `process` end to end: a paired device follows its terminal's foreground process through
/// `BelfryClient` over pinned mutual TLS, with a scripted reader and a clock moved by hand.
@Suite(.timeLimit(.minutes(1))) struct ProcessFollowEndToEndTests {
    let clock = ManualDataClock()
    let provider = EchoProvider()
    let reader = FakeProcessReader([FakeProcessReader.table(at: 1, [(42, 1)])])

    func makeHub() -> DataHub {
        DataHub(services: [ProcessesDataService(reader: reader, terminals: provider, now: { ProcessesServiceTests.now })],
                clock: clock, epoch: "epoch-3")
    }

    @Test func aDeviceFollowsItsTerminalAndAsksForOpenFilesAndChildren() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        reader.update {
            $0.details[42] = FakeProcessReader.detail(42, at: 1, cpu: 1, name: "zsh")
            $0.details[43] = FakeProcessReader.detail(43, at: 2, cpu: 1, name: "make")
            $0.files[43] = .found(ProcessOpenFiles(files: [ProcessOpenFile(fd: 1, kind: .pipe)], totalCount: 1))
            $0.identities = [ProcessIdentity(pid: 44, parentPid: 43, name: "cc", startedAt: ProcessesServiceTests.now)]
        }
        try await LoopbackServer.with(pairedClients: [book], dataHub: makeHub(), provider: provider) { server in
            let client = server.client(book)
            let terminal = try await client.create(CreateTerminalRequest(command: "zsh"))
            await provider.setForegroundPid(terminal.id, 42)
            let connection = try await client.dataConnection()
            let subscription = try await connection.subscribe(
                service: DataServiceName.processes, version: ProcessesService.version, topic: ProcessesService.processTopic,
                params: ProcessParams(target: .terminal(id: terminal.id)), as: ProcessSnapshot.self)
            #expect(subscription.opened.groups == ["cpu", "memory", "commandLine", "threads"])
            var updates = subscription.makeAsyncIterator()
            let first = try #require(try await updates.next())
            #expect(first.value.runState == .running && first.value.process?.name == "zsh")
            #expect(first.value.process?.commandLine == "p42 --flag")

            await provider.setForegroundPid(terminal.id, 43)
            _ = await clock.sleepers(where: { $0 == [.seconds(1)] })
            clock.advance(by: .seconds(1))
            let second = try #require(try await updates.next())
            #expect(second.value.pid == 43 && second.value.process?.name == "make")

            let files = try await subscription.request(ProcessesService.Request.openFiles, as: ProcessOpenFiles.self)
            #expect(files.files == [ProcessOpenFile(fd: 1, kind: .pipe)])
            let children = try await subscription.request(ProcessesService.Request.children, as: ProcessChildren.self)
            #expect(children.children.map(\.pid) == [44])

            try await client.terminate(terminal.id)
            _ = await clock.sleepers(where: { $0 == [.seconds(2)] })
            clock.advance(by: .seconds(1))
            do {
                while try await updates.next() != nil {}
                Issue.record("the subscription should end when the terminal does")
            } catch BelfryDataError.ended(let ended) {
                #expect(ended.reason == .targetEnded)
            }
            do {
                _ = try await connection.subscribe(service: DataServiceName.processes, version: ProcessesService.version,
                                                   topic: ProcessesService.processTopic,
                                                   params: ProcessParams(target: .terminal(id: "t99")), as: ProcessSnapshot.self)
                Issue.record("an unknown terminal should be refused")
            } catch BelfryDataError.refused(let error) {
                #expect(error.code == .notFound)
            }
            connection.close()
        }
    }

    @Test func observersCantFollowAProcess() async throws {
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers, .observeLocal],
                                      dataHub: makeHub(), provider: provider) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities == [])
            do {
                _ = try await connection.subscribe(service: DataServiceName.processes, version: ProcessesService.version,
                                                   topic: ProcessesService.processTopic, params: ProcessParams(target: .pid(42)),
                                                   as: ProcessSnapshot.self)
                Issue.record("an observer should not follow a process")
            } catch BelfryDataError.refused(let error) {
                #expect(error.code == .notPermitted)
            }
            #expect(reader.world.withLock { $0.identityReads } == 0)
            connection.close()
        }
    }
}
#endif
