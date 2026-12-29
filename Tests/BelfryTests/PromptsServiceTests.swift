// PromptsServiceTests.swift

#if os(macOS)
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
import Darwin
import Foundation
import Synchronization
import Testing

/// A detector fed by hand. `started` yields a continuation for each run.
final class FakePromptSource: PromptEventSource {
    private let installed = Mutex(true)
    let runs = AsyncStream<FakePromptRun>.makeStream()

    var isInstalled: Bool {
        get { installed.withLock { $0 } }
        set { installed.withLock { $0 = newValue } }
    }

    func run(onLine: @escaping @Sendable (Data) -> Void) async {
        let (ended, end) = AsyncStream<Void>.makeStream()
        runs.continuation.yield(FakePromptRun(send: { onLine(Data($0.utf8)) }, end: { end.finish() }))
        for await _ in ended {}
    }
}

struct FakePromptRun: Sendable {
    let send: @Sendable (String) -> Void
    let end: @Sendable () -> Void
}

/// Scripted processes, for `PromptResolver`.
final class FakePrograms: Sendable {
    struct State {
        var facts: [Int32: ProcessFacts] = [:]
        var signers: [Int32: ProgramSigner] = [:]
        var withTerminal: Set<Int32> = []
        var terminals: [TerminalInfo] = []
    }

    static let own: Int32 = 500
    let state = Mutex(State())

    init() { add(Self.own, parent: 1, start: 1_000) }

    func add(_ pid: Int32, parent: Int32, start: UInt64, session: Int32? = nil) {
        state.withLock { $0.facts[pid] = ProcessFacts(pid: pid, parent: parent, startTime: start, session: session ?? pid, name: "p\(pid)") }
    }

    func remove(_ pid: Int32) { state.withLock { $0.facts[pid] = nil } }

    func addTerminal(_ id: String, shell: Int32) {
        state.withLock {
            $0.withTerminal.insert(shell)
            $0.terminals.append(TerminalInfo(id: id, title: id, pid: shell, createdAt: Date(timeIntervalSince1970: 100), columns: 80, rows: 24,
                                             pixelWidth: 0, pixelHeight: 0, observerCount: 0, state: .running))
        }
    }

    var resolver: PromptResolver {
        PromptResolver(ownPID: Self.own, facts: { pid in self.state.withLock { $0.facts[pid] } },
                       signer: { pid in self.state.withLock { $0.signers[pid] } },
                       hasTerminal: { pid in self.state.withLock { $0.facts[pid] == nil ? nil : $0.withTerminal.contains(pid) } },
                       terminals: { self.state.withLock { $0.terminals } })
    }
}

@Suite(.timeLimit(.minutes(1))) struct PromptsServiceTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// The Windows project's `issues/0024/sample-events.jsonl`, 2026-12-28.
    static let sample = #"""
{"v":1,"event":"appeared","time":"2026-12-28T20:15:04.000Z","id":"p-3f9c2a7be41d","firstSeen":"2026-12-28T20:15:04.000Z","kind":"folder","permission":"kTCCServiceSystemPolicyDesktopFolder","state":"visible","window":{"number":4711,"ownerPid":402,"ownerStart":1798470000000000},"accessing":{"pid":812,"start":1798488903120345,"name":"ls","path":"/bin/ls","parents":[{"pid":790,"start":1798488000000000},{"pid":655,"start":1798481000000000}]},"requesting":{"pid":301,"start":1798480000000000,"name":"sandboxd","path":"/usr/libexec/sandboxd"},"responsible":{"pid":655,"start":1798481000000000,"name":"Example","path":"/Applications/Example.app/Contents/MacOS/Example","identifier":"com.example.host"}}
{"v":1,"event":"ready","time":"2026-12-28T20:15:05.000Z"}
{"v":1,"event":"appeared","time":"2026-12-28T20:16:00.000Z","id":"p-81d0c65e92fa","firstSeen":"2026-12-28T20:16:00.000Z","kind":"privacy","state":"visible","window":{"number":4720,"ownerPid":402,"ownerStart":1798470000000000}}
{"v":1,"event":"updated","time":"2026-12-28T20:16:01.000Z","id":"p-81d0c65e92fa","kind":"camera","permission":"kTCCServiceCamera","accessing":{"pid":900,"start":1798489000000000,"name":"Sample","path":"/Applications/Sample.app/Contents/MacOS/Sample","parents":[],"parentsComplete":false},"responsible":{"pid":900,"start":1798489000000000,"name":"Sample","path":"/Applications/Sample.app/Contents/MacOS/Sample","identifier":"com.example.sample"}}
{"v":1,"event":"cleared","time":"2026-12-28T20:16:20.000Z","id":"p-81d0c65e92fa"}
{"v":1,"event":"appeared","time":"2026-12-28T20:17:00.000Z","id":"p-c4470b1fd3e8","firstSeen":"2026-12-28T20:17:00.000Z","kind":"keychain-or-password","state":"visible","window":{"number":4733,"ownerPid":510,"ownerStart":1798470000000000}}
{"v":1,"event":"updated","time":"2026-12-28T20:18:00.000Z","id":"p-3f9c2a7be41d","state":"unknown","reason":"screen-locked"}
{"v":1,"event":"updated","time":"2026-12-28T20:18:00.000Z","id":"p-c4470b1fd3e8","state":"unknown","reason":"screen-locked"}
{"v":1,"event":"appeared","time":"2026-12-28T20:20:00.000Z","id":"p-3f9c2a7be41d","firstSeen":"2026-12-28T20:15:04.000Z","kind":"folder","permission":"kTCCServiceSystemPolicyDesktopFolder","state":"visible","window":{"number":4711,"ownerPid":402,"ownerStart":1798470000000000},"accessing":{"pid":812,"start":1798488903120345,"name":"ls","path":"/bin/ls","parents":[{"pid":790,"start":1798488000000000},{"pid":655,"start":1798481000000000}]},"requesting":{"pid":301,"start":1798480000000000,"name":"sandboxd","path":"/usr/libexec/sandboxd"},"responsible":{"pid":655,"start":1798481000000000,"name":"Example","path":"/Applications/Example.app/Contents/MacOS/Example","identifier":"com.example.host"}}
{"v":1,"event":"ready","time":"2026-12-28T20:20:00.000Z"}
{"v":1,"event":"blind","time":"2026-12-28T20:21:00.000Z","reason":"cannot-list-windows"}
{"v":1,"event":"ready","time":"2026-12-28T20:22:00.000Z"}
{"v":1,"event":"some-future-event","time":"2026-12-28T20:22:30.000Z","newField":true}
"""#.split(separator: "\n").map(String.init)

    static func process(_ pid: Int32, _ start: UInt64?, name: String? = nil, parents: [(Int32, UInt64)]? = nil) -> PromptEvent.Process {
        PromptEvent.Process(pid: pid, start: start, name: name, parents: parents?.map { PromptEvent.Program(pid: $0.0, start: $0.1) })
    }

    // MARK: Wire

    @Test func aSnapshotRoundTripsAndUnknownValuesAreKept() throws {
        let json = Data(#"""
        {"asOf":"2027-01-15T08:00:00Z","watcher":"napping","omitted":2,"complete":false,"prompts":[{"id":"p-1","kind":"smell",
        "permission":"kTCCServiceNew","firstSeenAt":"2027-01-15T07:59:00Z","origin":"moon","source":"x","later":1},
        {"id":"p-2","kind":"keychain-or-password","firstSeenAt":"2027-01-15T07:59:00Z","origin":"unknown"}]}
        """#.utf8)
        let snapshot = try BelfryJSON.decoder().decode(PromptsSnapshot.self, from: json)
        #expect(snapshot.watcher == .unknown("napping") && snapshot.omitted == 2 && snapshot.complete == false)
        #expect(snapshot.prompts[0].kind == .unknown("smell") && snapshot.prompts[0].origin == .unknown("moon"))
        #expect(snapshot.prompts[0].source == .unknown("x") && snapshot.prompts[0].permission?.rawValue == "kTCCServiceNew")
        #expect(snapshot.prompts[1].kind == .keychainOrPassword && snapshot.prompts[1].origin == .notKnown)
        #expect(snapshot.prompts[1].appNameVerified == nil)
        #expect(try BelfryJSON.decoder().decode(PromptsSnapshot.self, from: BelfryJSON.encoder().encode(snapshot)) == snapshot)
    }

    @Test func aMissingPromptIsClearedOnlyInAFullList() {
        func means(_ watcher: PromptWatcherState, _ complete: Bool?, _ omitted: Int?) -> Bool {
            PromptsSnapshot(prompts: [], omitted: omitted, asOf: Self.now, watcher: watcher, complete: complete).missingMeansCleared
        }
        #expect(means(.running, nil, nil) && means(.running, true, 0))
        #expect(!means(.running, false, nil) && !means(.failed, nil, nil) && !means(.running, nil, 1))
    }

    // MARK: Events

    @Test func theSampleRunReadsAsDescribed() throws {
        var table = PromptTable()
        var steps: [(open: [String], watcher: PromptTable.Watcher)] = []
        for line in Self.sample {
            let event = try #require(PromptEvent(line: Data(line.utf8)))
            _ = table.apply(event, now: Self.now)
            steps.append((table.prompts.keys.sorted(), table.watcher))
            if steps.count == 4 {
                let camera = try #require(table.prompts["p-81d0c65e92fa"])
                #expect(camera.kind == .camera && camera.permission == .camera && camera.accessing?.name == "Sample")
            }
        }
        let folder = "p-3f9c2a7be41d", camera = "p-81d0c65e92fa", password = "p-c4470b1fd3e8"
        #expect(steps.map(\.open) == [[folder], [folder], [folder, camera], [folder, camera], [folder], [folder, password], [folder, password],
                                      [folder, password], [folder, password], [folder], [folder], [], []])
        #expect(steps[0].watcher == .starting && steps[1].watcher == .ready(complete: true) && steps[10].watcher == .blind)
        #expect(steps[12].watcher == .ready(complete: true))
    }

    @Test func anIncompleteListAndANewRunKeepPromptsAndTheEarliestTime() throws {
        var table = PromptTable()
        func send(_ json: String) { _ = PromptEvent(line: Data(json.utf8)).map { table.apply($0, now: Self.now) } }
        send(#"{"v":1,"event":"appeared","id":"a","firstSeen":"2026-12-28T20:15:04.120Z","kind":"camera"}"#)
        send(#"{"v":1,"event":"ready"}"#)
        table.begin()
        send(#"{"v":1,"event":"ready","complete":false}"#)
        #expect(Array(table.prompts.keys) == ["a"] && table.watcher == .ready(complete: false))
        send(#"{"v":1,"event":"appeared","id":"a","firstSeen":"2026-12-28T21:00:00Z"}"#)
        #expect(table.prompts["a"]?.kind == .camera && table.prompts["a"]?.firstSeenAt == PromptEvent.date("2026-12-28T20:15:04.120Z"))
        send(#"{"v":1,"event":"ready"}"#)
        #expect(Array(table.prompts.keys) == ["a"])
        // Not listed again before this one: gone, although nothing marked it.
        send(#"{"v":1,"event":"ready"}"#)
        #expect(table.prompts.isEmpty)
    }

    @Test func linesThatArentEventsOfThisVersionAreIgnored() {
        for line in ["", "x", "{}", #"{"v":2,"event":"ready"}"#, #"{"v":1,"event":"ready","x":""# + String(repeating: "a", count: 70_000) + "\"}"] {
            #expect(PromptEvent(line: Data(line.utf8)) == nil)
        }
        var table = PromptTable()
        for id in ["", "a/b", "a b", String(repeating: "a", count: 65)] {
            let event = PromptEvent(line: Data(#"{"v":1,"event":"appeared","id":"\#(id)"}"#.utf8))
            _ = event.map { table.apply($0, now: Self.now) }
        }
        #expect(table.prompts.isEmpty)
    }

    // MARK: Origin

    @Test func aProgramInATerminalIsFoundByItsParentsAndItsSession() async {
        let programs = FakePrograms()
        programs.add(600, parent: FakePrograms.own, start: 2_000)
        programs.add(601, parent: 600, start: 3_000)
        programs.add(602, parent: 1, start: 3_500, session: 600)
        programs.addTerminal("t1", shell: 600)
        let responsible = Self.process(FakePrograms.own, 1_000)
        let found = await programs.resolver.resolve(accessing: Self.process(601, 3_000, name: "ls\u{202E}\n"), responsible: responsible)
        #expect(found == PromptFacts(origin: .thisServer, source: .terminal, terminalID: "t1", programName: "ls"))
        #expect(await programs.resolver.resolve(accessing: Self.process(602, 3_500), responsible: nil).terminalID == "t1")
        // It has exited: its parents in the event are enough.
        programs.remove(601)
        #expect(await programs.resolver.resolve(accessing: Self.process(601, 3_000, parents: [(600, 2_000)]), responsible: nil).terminalID == "t1")
        // A reused PID is another program.
        #expect(await programs.resolver.resolve(accessing: Self.process(600, 1_999), responsible: nil).origin == .notKnown)
        #expect(await programs.resolver.resolve(accessing: Self.process(601, 3_000, parents: [(600, 1_999)]), responsible: nil).origin == .notKnown)
    }

    @Test func theServersOwnWorkIsToldFromAnUnknownTerminal() async {
        let programs = FakePrograms()
        programs.add(700, parent: FakePrograms.own, start: 2_000)
        programs.add(701, parent: FakePrograms.own, start: 2_000)
        programs.state.withLock { _ = $0.withTerminal.insert(701) }
        let resolver = programs.resolver
        #expect(await resolver.resolve(accessing: Self.process(700, 2_000), responsible: nil) == PromptFacts(origin: .thisServer, source: .server))
        #expect(await resolver.resolve(accessing: Self.process(701, 2_000), responsible: nil) == PromptFacts(origin: .thisServer, source: .terminal))
        #expect(await resolver.resolve(accessing: Self.process(FakePrograms.own, 1_000), responsible: nil).source == .server)
        // Only the responsible process says so: it can't tell which of the two.
        #expect(await resolver.resolve(accessing: nil, responsible: Self.process(FakePrograms.own, 1_000)) == PromptFacts(origin: .thisServer))
    }

    @Test func otherAppsAreToldBySignatureNeverByName() async {
        let programs = FakePrograms()
        for (pid, signer) in [(800, ProgramSigner.batty), (801, .belfry), (802, .other)] as [(Int32, ProgramSigner)] {
            programs.add(pid, parent: 1, start: 9)
            programs.state.withLock { $0.signers[pid] = signer }
        }
        programs.add(803, parent: 1, start: 9)
        func origin(_ pid: Int32, _ start: UInt64?) async -> PromptFacts {
            await programs.resolver.resolve(accessing: nil, responsible: Self.process(pid, start, name: "Belfry"))
        }
        #expect(await origin(800, 9) == PromptFacts(origin: .batty))
        #expect(await origin(801, 9) == PromptFacts(origin: .otherBelfry))
        #expect(await origin(802, 9) == PromptFacts(origin: .otherApp, appName: "Belfry"))
        for (pid, start) in [(803, 9), (800, 8), (999, 9), (800, nil)] as [(Int32, UInt64?)] { #expect(await origin(pid, start).origin == .notKnown) }
    }

    @Test func onlyOurDeveloperIDSignatureCounts() {
        func signer(_ identifier: String?, team: String? = "XV8BAAVZ6V", category: UInt32? = 6, flags: UInt32 = 0x2201_0001) -> ProgramSigner {
            ProgramSigner(.init(flags: flags, category: category, identifier: identifier, team: team))
        }
        #expect(signer("BattyHost") == .batty && signer("belfry-host") == .belfry)
        #expect(signer("BattyHost", team: nil) == .other && signer("BattyHost", team: "ABCDE12345") == .other)
        #expect(signer("BattyHost", category: 10) == .other && signer("BattyHost", category: nil) == .other)
        #expect(signer("BattyHost", flags: 0x2201_0000) == .other && signer("BattyHost", flags: 0x3201_0001) == .other)
        #expect(signer("co.sstools.Other") == .other && signer(nil) == .other)
        #expect(ProgramSigner.of(getpid()) == .other && ProgramSigner.of(Int32.max) == nil)
        #expect(ProgramSigner.signature(of: 1)?.identifier == "com.apple.xpc.launchd")
    }

    @Test func namesAreOneShortLine() {
        #expect(PromptResolver.name("a\nb\u{1B}[31m") == "a b [31m")
        #expect(PromptResolver.name(" \n ") == nil && PromptResolver.name(nil) == nil)
        #expect(PromptResolver.name(String(repeating: "é", count: 100))?.utf8.count == 128)
        #expect(PromptResolver.name(String(repeating: "👩‍👩‍👧", count: 20)).map { $0.utf8.count <= 128 && $0.allSatisfy { $0 == "👩‍👩‍👧" } } == true)
    }

    // MARK: Detector

    static let appeared = #"{"v":1,"event":"appeared","id":"a","firstSeen":"2026-12-28T20:15:04.120Z","kind":"camera"}"#
    static let ready = #"{"v":1,"event":"ready"}"#

    @Test func theDetectorRunsWhileWatchedAndFiveMinutesAfter() async throws {
        let source = FakePromptSource(), clock = ManualDataClock()
        let watch = PromptWatch(source: source, resolver: FakePrograms().resolver, enabled: true, clock: clock, now: { Self.now })
        var runs = source.runs.stream.makeAsyncIterator()
        var changes: AsyncStream<Void>? = await watch.changes()
        let first = try #require(await runs.next())
        first.send(Self.appeared)
        first.send(Self.ready)
        let current = await watch.current()
        #expect(current.prompts.map(\.id) == ["a"] && current.watcher == .running && current.complete)

        // A short disconnect: the same run goes on.
        changes = nil
        _ = await clock.sleepers(where: { $0.contains(PromptWatch.idleTime) })
        changes = await watch.changes()
        _ = await clock.sleepers(where: { !$0.contains(PromptWatch.idleTime) })
        #expect(await watch.current().watcher == .running)

        changes = nil
        _ = await clock.sleepers(where: { $0.contains(PromptWatch.idleTime) })
        clock.advance(by: PromptWatch.idleTime)
        first.end()
        while await watch.isRunning { await Task.yield() }
        changes = await watch.changes()
        #expect(changes != nil)
        let second = try #require(await runs.next())
        second.send(Self.ready)
        #expect(await watch.current().prompts.isEmpty)
        second.end()
        await watch.stop()
    }

    @Test func anEndedDetectorKeepsItsPromptsFailsAndIsStartedAgain() async throws {
        let source = FakePromptSource(), clock = ManualDataClock()
        let watch = PromptWatch(source: source, resolver: FakePrograms().resolver, enabled: true, clock: clock, now: { Self.now })
        var runs = source.runs.stream.makeAsyncIterator()
        var changes = await watch.changes().makeAsyncIterator()
        let first = try #require(await runs.next())
        first.send(Self.appeared)
        first.send(Self.ready)
        while await watch.current().watcher != .running { _ = await changes.next() }
        first.end()
        while await watch.current().watcher != .failed { _ = await changes.next() }
        #expect(await watch.current().prompts.map(\.id) == ["a"])
        let retry = PromptWatch.retries[1]
        _ = await clock.sleepers(where: { $0.contains(retry) })
        clock.advance(by: retry)
        let second = try #require(await runs.next())
        #expect(await watch.current().watcher == .failed)
        second.send(Self.ready)
        while await watch.current().watcher != .running { _ = await changes.next() }
        #expect(await watch.current().prompts.isEmpty)
        second.end()
        await watch.stop()
    }

    @Test func offMissingAndSilentAreSaidSo() async throws {
        let source = FakePromptSource(), clock = ManualDataClock()
        let watch = PromptWatch(source: source, resolver: FakePrograms().resolver, enabled: false, clock: clock, now: { Self.now })
        let changes = await watch.changes()
        #expect(await watch.current().watcher == .off)
        #expect(await watch.setting == LocalPromptAlerts(enabled: false, watcher: .off))
        source.isInstalled = false
        await watch.setEnabled(true)
        #expect(await watch.current().watcher == .notInstalled)
        #expect(await watch.setting == LocalPromptAlerts(enabled: true, watcher: .notInstalled))
        source.isInstalled = true
        _ = await clock.sleepers(where: { $0.contains(PromptWatch.missingRetry) })
        clock.advance(by: PromptWatch.missingRetry)
        var runs = source.runs.stream.makeAsyncIterator()
        let run = try #require(await runs.next())
        _ = await clock.sleepers(where: { $0.contains(PromptWatch.missingRetry + PromptWatch.startTime) })
        clock.advance(by: PromptWatch.startTime)
        while await watch.current().watcher != .failed { await Task.yield() }
        run.send(Self.appeared)
        run.send(Self.ready)
        while await watch.current().watcher != .running { await Task.yield() }
        run.end()
        await watch.setEnabled(false)
        let off = await watch.current()
        #expect(off.watcher == .off && off.prompts.isEmpty)
        withExtendedLifetime(changes) {}
    }

    // MARK: End to end

    @Test func aTestServerServesTheEventsInAFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prompts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("events.jsonl")
        try Data(Self.sample.prefix(2).joined(separator: "\n").utf8 + Data("\n".utf8)).write(to: file)
        #expect(try TestServerOptions.parse(["--prompt-events", file.path]).promptEvents == file.path)

        let provider = EchoProvider()
        let watch = PromptWatch(source: PromptEventFile(path: file.path), terminals: provider, enabled: true)
        let hub = DataHub(services: [PromptsDataService(watch: watch, terminals: provider)])
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            #expect(connection.hello.capabilities == ["prompts/1"])
            let subscription = try await connection.subscribe(
                DataOpen(service: DataServiceName.prompts, version: PromptsService.version, topic: PromptsService.topic), as: PromptsSnapshot.self)
            var updates = subscription.makeAsyncIterator()
            let first = try #require(try await updates.next()).value
            #expect(first.watcher == .running && first.missingMeansCleared)
            #expect(first.prompts.map(\.kind) == [.folder] && first.prompts.first?.programName == "ls")
            #expect(first.prompts.first?.origin == .notKnown)
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((Self.sample[2] + "\n").utf8))
            #expect(try await updates.next()?.value.prompts.map(\.kind) == [.folder, .privacy])
            try handle.write(contentsOf: Data((Self.sample[10] + "\n").utf8))
            let blind = try #require(try await updates.next()).value
            #expect(blind.watcher == .failed && blind.prompts.count == 2 && !blind.missingMeansCleared)
            connection.close()
        }
        await watch.stop()
    }

    @Test func aDeviceThatOnlyWatchesIsntOfferedIt() async throws {
        let provider = EchoProvider()
        let watch = PromptWatch(source: FakePromptSource(), terminals: provider, enabled: true)
        let hub = DataHub(services: [PromptsDataService(watch: watch, terminals: provider)])
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers, .observeLocal], dataHub: hub) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities.isEmpty)
            connection.close()
        }
    }

    @Test func theSwitchIsKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prompts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let logger = BelfryLogging.logger("Tests")
        #expect(!PromptAlertSettings.isEnabled(in: folder, logger: logger))
        try PromptAlertSettings.save(true, in: folder)
        #expect(PromptAlertSettings.isEnabled(in: folder, logger: logger))
        try Data("x".utf8).write(to: folder.appendingPathComponent(PromptAlertSettings.fileName))
        #expect(!PromptAlertSettings.isEnabled(in: folder, logger: logger))
    }
}
#endif
