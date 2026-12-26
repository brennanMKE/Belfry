// LogsShowTests.swift

#if os(macOS)
@testable import BelfryClient
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
import Foundation
import Testing

enum ShowLines {
    /// 2026-12-10T15:43:54Z, the second `LogLines` records fall in.
    static let second: Int64 = 1_796_917_434
    static func since(micros: Int64 = 0) -> LogTime { LogTime(microsecondsSince1970: second * 1_000_000 + micros) }
    static let finished = #"{"count":3,"finished":1}"#
    static let activity = #"{"eventType":"activityCreateEvent","timestamp":"2026-12-10 07:43:54.999999-0800","processID":42}"#

    static func params(_ predicate: String = LogLines.predicate, since: LogTime = since(), until: LogTime? = nil,
                       limit: Int? = nil, level: LogLevel? = nil) -> LogShowParams {
        LogShowParams(query: .predicate(predicate), since: since, until: until, limit: limit, level: level)
    }
}

extension DataPipe {
    func openHistory(_ channel: UInt32) throws {
        try send(.open(channel: channel, DataOpen(service: "logs", version: 1, topic: "history")))
    }

    func show(_ channel: UInt32, id: UInt32, _ params: LogShowParams) throws {
        try send(.request(channel: channel, requestID: id, DataRequest(name: "show", params: try JSONValue(encoding: params))))
    }

    func response(_ channel: UInt32, id: UInt32) async throws -> DataResponse? {
        guard case .response(_, _, let response) = try await take({
            if case .response(channel, id, _) = $0 { true } else { false }
        }) else { return nil }
        return response
    }

    func shown(_ channel: UInt32, id: UInt32) async throws -> LogBatch? {
        guard case .ok(let json) = try await response(channel, id: id) else { return nil }
        return try json.decode(LogBatch.self)
    }
}

/// `logs/1 show` through `log show`, scripted by `FakeLogRunner`.
@Suite(.timeLimit(.minutes(1))) struct LogsShowTests {
    typealias Process = FakeLogRunner.Process

    @Test func showRunsLogShowAndAnswersTheNewestRecordsCountingTheRest() async throws {
        let fixture = LogsFixture { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        #expect(fixture.runner.commands.isEmpty)

        let predicate = #"subsystem == "com.example.app" AND eventMessage CONTAINS "a b; $(rm -rf /) `x` 'y'""#
        try pipe.show(1, id: 1, ShowLines.params(predicate, since: ShowLines.since(micros: 100), limit: 5))
        let process = try #require(await starts.next())
        #expect(process.command == CommandSpec(
            executable: "/usr/bin/log",
            arguments: ["show", "--style", "ndjson", "--start", "@1796917434", "--predicate", predicate],
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"], workingDirectory: "/", timeout: .seconds(10),
            stdoutLimit: LogsDataService.maxLineBytes, stderrLimit: LogsDataService.maxRefusalBytes))

        // Records before `since`'s microsecond, other events, Belfry's own records and the closing
        // count are left out uncounted; of the 201 matches the newest 5 are answered.
        process.emit(LogLines.lines(1...150))
        process.emit(ShowLines.activity, LogLines.line(151, subsystem: LogsFixture.ownSubsystem))
        process.emitTruncated(LogLines.line(152))
        process.emit(LogLines.lines(153...301))
        process.emit(ShowLines.finished)
        process.end(.exited(0))
        let batch = try #require(try await pipe.shown(1, id: 1))
        #expect(batch.records.map(\.message) == LogLines.messages(297...301))
        #expect(batch.dropped == 196)
        #expect(batch.records.first == LogRecord(time: try #require(LogTime("2026-12-10 07:43:54.000297-0800")), level: .default,
                                                 subsystem: "com.example.app", category: "general", process: "app", pid: 42,
                                                 message: "m297"))

        // A predicate naming Belfry's subsystem gets its records; the default limit is 2,000.
        let own = #"subsystem == "co.sstools.Belfry.test""#
        try pipe.show(1, id: 2, ShowLines.params(own))
        let named = try #require(await starts.next())
        named.emit(LogLines.line(1, subsystem: LogsFixture.ownSubsystem), LogLines.line(2))
        named.end(.exited(0))
        let both = try #require(try await pipe.shown(1, id: 2))
        #expect(both.dropped == 0 && both.records.map(\.message) == ["m1", "m2"])
        #expect(both.records.map(\.subsystem) == [LogsFixture.ownSubsystem, "com.example.app"])
        #expect(fixture.service.showsInFlight == 0)
        await pipe.disconnect()
    }

    @Test func levelsMapOntoInfoAndDebugAndSinceIsCutToItsSecond() async throws {
        let fixture = LogsFixture { $0.end(.exited(0)) }
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let cases: [(LogLevel?, LogTime, [String])] = [
            (nil, ShowLines.since(micros: 999_999), []),
            (.default, ShowLines.since(), []),
            (.info, ShowLines.since(), ["--info"]),
            (.debug, ShowLines.since(), ["--info", "--debug"]),
            (nil, LogTime(microsecondsSince1970: -1), []),
        ]
        for (index, (level, since, flags)) in cases.enumerated() {
            let id = UInt32(index + 1)
            try pipe.show(1, id: id, ShowLines.params(since: since, level: level))
            #expect(try await pipe.shown(1, id: id) == LogBatch(records: []))
            let start = since.microsecondsSince1970 < 0 ? "@-1" : "@1796917434"
            #expect(fixture.runner.commands[index].arguments
                    == ["show", "--style", "ndjson", "--start", start] + flags + ["--predicate", LogLines.predicate])
        }
        await pipe.disconnect()
    }

    @Test func untilEndsAtTheSecondAtOrAfterItAndOnlyRecordsBeforeItAreAnswered() async throws {
        let fixture = LogsFixture { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))

        try pipe.show(1, id: 1, ShowLines.params(since: ShowLines.since(micros: 100), until: ShowLines.since(micros: 250), limit: 5,
                                                 level: .info))
        let process = try #require(await starts.next())
        #expect(process.command == CommandSpec(
            executable: "/usr/bin/log",
            arguments: ["show", "--style", "ndjson", "--start", "@1796917434", "--end", "@1796917435", "--info",
                        "--predicate", LogLines.predicate],
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"], workingDirectory: "/", timeout: .seconds(10),
            stdoutLimit: LogsDataService.maxLineBytes, stderrLimit: LogsDataService.maxRefusalBytes))

        // `log` reads the whole second; records at or after `until` are left out uncounted, and the
        // newest 5 before it are answered, the 145 older ones in the window counted.
        process.emit(LogLines.lines(1...300))
        process.end(.exited(0))
        let batch = try #require(try await pipe.shown(1, id: 1))
        #expect(batch.records.map(\.message) == LogLines.messages(245...249))
        #expect(batch.dropped == 145)

        // A full window's newest 2,000 (the default limit) before `until`.
        let busy = LogsFixture { process in
            process.emit((1...2_600).map { LogLines.line($0) })
            process.end(.exited(0))
        }
        let (other, _) = try await busy.connected()
        try other.openHistory(1)
        #expect(try await other.control(1) == .opened(channel: 1, LogsFixture.opened))
        try other.show(1, id: 1, ShowLines.params(until: ShowLines.since(micros: 2_501)))
        let newest = try #require(try await other.shown(1, id: 1))
        #expect(newest.records.map(\.message) == LogLines.messages(501...2_500))
        #expect(newest.dropped == 500)
        #expect(fixture.service.showsInFlight == 0 && busy.service.showsInFlight == 0)
        await pipe.disconnect()
        await other.disconnect()
    }

    @Test func endIsTheCeilingSecondOfUntil() async throws {
        let fixture = LogsFixture { $0.end(.exited(0)) }
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let second = ShowLines.second * 1_000_000
        let cases: [(LogTime, LogTime, [String])] = [
            (ShowLines.since(), ShowLines.since(micros: 1), ["--start", "@1796917434", "--end", "@1796917435"]),
            (ShowLines.since(), LogTime(microsecondsSince1970: second + 1_000_000), ["--start", "@1796917434", "--end", "@1796917435"]),
            (ShowLines.since(micros: 999_998), ShowLines.since(micros: 999_999), ["--start", "@1796917434", "--end", "@1796917435"]),
            (LogTime(microsecondsSince1970: -2_000_000), LogTime(microsecondsSince1970: -1), ["--start", "@-2", "--end", "@0"]),
            (LogTime(microsecondsSince1970: -3_000_000), LogTime(microsecondsSince1970: -1_500_000), ["--start", "@-3", "--end", "@-1"]),
        ]
        for (index, (since, until, window)) in cases.enumerated() {
            let id = UInt32(index + 1)
            try pipe.show(1, id: id, ShowLines.params(since: since, until: until))
            #expect(try await pipe.shown(1, id: id) == LogBatch(records: []))
            #expect(fixture.runner.commands[index].arguments == ["show", "--style", "ndjson"] + window + ["--predicate", LogLines.predicate])
        }
        await pipe.disconnect()
    }

    @Test func untilAtOrBeforeSinceIsRefusedBeforeAnythingRuns() async throws {
        let fixture = LogsFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        for (index, until) in [ShowLines.since(micros: 100), ShowLines.since(micros: 99), ShowLines.since()].enumerated() {
            let id = UInt32(index + 1)
            try pipe.show(1, id: id, ShowLines.params(since: ShowLines.since(micros: 100), until: until))
            #expect(try await pipe.response(1, id: id) == .error(DataError(code: .badParams, message: "until must be later than since")))
        }
        #expect(fixture.runner.commands.isEmpty)
        await pipe.disconnect()
    }

    @Test func badParamsAreAnsweredBeforeAnythingRuns() async throws {
        let fixture = LogsFixture()
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        var id: UInt32 = 0
        func answer(_ request: DataRequest) async throws -> DataErrorCode? {
            id += 1
            try pipe.send(.request(channel: 1, requestID: id, request))
            guard case .error(let error) = try await pipe.response(1, id: id) else { return nil }
            return error.code
        }
        func show(_ params: LogShowParams) throws -> DataRequest {
            DataRequest(name: "show", params: try JSONValue(encoding: params))
        }

        #expect(try await answer(DataRequest(name: "tail")) == .unknownRequest)
        #expect(try await answer(DataRequest(name: "show")) == .badParams)
        #expect(try await answer(DataRequest(name: "show", params: .object(["query": .object(["macos": .object(["predicate": .string("p")])])])))
                == .badParams)
        #expect(try await answer(show(ShowLines.params(limit: 0))) == .badParams)
        #expect(try await answer(show(ShowLines.params(limit: 2_001))) == .badParams)
        #expect(try await answer(show(ShowLines.params(" "))) == .badParams)
        #expect(try await answer(show(ShowLines.params(String(repeating: "a", count: 2_049)))) == .badParams)
        #expect(try await answer(show(ShowLines.params(#"eventMessage CONTAINS "x""#, level: .debug))) == .badParams)
        #expect(try await answer(show(ShowLines.params(level: .error))) == .badParams)
        #expect(try await answer(show(LogShowParams(query: .journald(JournaldLogQuery(unit: "ssh.service")), since: ShowLines.since())))
                == .unsupportedDialect)
        #expect(fixture.runner.commands.isEmpty)

        // history takes no params.
        try pipe.send(.open(channel: 2, DataOpen(service: "logs", version: 1, topic: "history", params: .object(["since": .int(1)]))))
        #expect(try await pipe.refusal(2) == .badParams)
        try pipe.send(.open(channel: 2, DataOpen(service: "logs", version: 1, topic: "history", params: .object([:]))))
        #expect(try await pipe.control(2) == .opened(channel: 2, LogsFixture.opened))
        await pipe.disconnect()
    }

    @Test func logRefusingThePredicateIsBadParamsWithItsMessage() async throws {
        let refusal = #"log: Bad predicate (Unable to parse the format string "foo =="): foo =="#
        let fixture = LogsFixture { $0.end(.exited(64), stderr: refusal + "\n") }
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        try pipe.show(1, id: 1, ShowLines.params("foo =="))
        #expect(try await pipe.response(1, id: 1) == .error(DataError(code: .badParams, message: refusal)))
        #expect(fixture.service.showsInFlight == 0)
        await pipe.disconnect()
    }

    @Test func aShowThatTimesOutOrReadsTooMuchIsRefusedWithoutRecords() async throws {
        let fixture = LogsFixture(maxShowOutputBytes: 2_000) { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))

        // The runner kills it at the 10 s deadline in the CommandSpec.
        try pipe.show(1, id: 1, ShowLines.params())
        let slow = try #require(await starts.next())
        #expect(slow.command.timeout == .seconds(10))
        slow.emit(LogLines.line(1))
        slow.end(.timedOut)
        #expect(try await pipe.response(1, id: 1) == .error(DataError(
            code: .timedOut, message: "log took longer than 10 s; ask with a later since or a narrower query")))

        // Past the output cap the process is killed and nothing is answered.
        try pipe.show(1, id: 2, ShowLines.params())
        let large = try #require(await starts.next())
        large.emit(LogLines.lines(1...20))
        #expect(await large.ended() == .interrupted)
        #expect(try await pipe.response(1, id: 2) == .error(DataError(
            code: .limit, message: "the log since then is more than 2000 bytes; ask with a later since or a narrower query",
            reason: DataErrorReason.showTooLarge)))
        #expect(fixture.service.showsInFlight == 0)
        await pipe.disconnect()
    }

    @Test func atMostTwoShowsRunAtOnceAndClosingTheChannelKillsThem() async throws {
        let fixture = LogsFixture { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        try pipe.openHistory(2)
        #expect(try await pipe.control(2) == .opened(channel: 2, LogsFixture.opened))

        // Each request runs in its own task, so two sent together can start in either order.
        try pipe.show(1, id: 1, ShowLines.params())
        let first = try #require(await starts.next())
        try pipe.show(2, id: 2, ShowLines.params())
        let second = try #require(await starts.next())
        try pipe.show(1, id: 3, ShowLines.params())
        #expect(try await pipe.response(1, id: 3) == .error(DataError(
            code: .limit, message: "the server runs at most 2 log history requests at once; try again when one finishes",
            reason: DataErrorReason.showBusy)))

        // One finishing frees its place.
        second.emit(LogLines.line(7))
        second.end(.exited(0))
        #expect(try #require(try await pipe.shown(2, id: 2)).records.map(\.message) == ["m7"])
        try pipe.show(2, id: 4, ShowLines.params())
        let third = try #require(await starts.next())

        // Closing a channel cancels its show and kills its log; no answer follows.
        try pipe.send(.close(channel: 1))
        #expect(await first.ended() == .interrupted)
        third.end(.exited(0))
        #expect(try await pipe.shown(2, id: 4) == LogBatch(records: []))
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        #expect(try await pipe.barrier(1) == .error(DataError(code: .unknownRequest, message: "logs/1 requests: show")))
        await pipe.disconnect()
        #expect(fixture.runner.commands.count == 3)
    }

    @Test func cancellingAShowKillsLogAndFreesItsPlace() async throws {
        let fixture = LogsFixture { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let caller = try Caller.resolve(LogsFixture.book, in: fixture.devices)
        let open = DataOpen(service: "logs", version: 1, topic: "history")
        let request = DataRequest(name: "show", params: try JSONValue(encoding: ShowLines.params()))
        let service = fixture.service
        let task = Task { () -> DataError? in
            do throws(DataError) {
                _ = try await service.request(request, on: open, for: caller)
                return nil
            } catch {
                return error
            }
        }
        let process = try #require(await starts.next())
        #expect(service.showsInFlight == 1)
        task.cancel()
        #expect(await process.ended() == .interrupted)
        #expect(await task.value == DataError(code: .failed, message: "the log history was stopped"))
        #expect(service.showsInFlight == 0)
    }

    @Test func aHistoryChannelDoesNotCountTowardTheStreamLimitAndStreamsCarryShowToo() async throws {
        let fixture = LogsFixture { process in
            if process.command.arguments.first == "show" {
                process.emit(LogLines.line(3))
                process.end(.exited(0))
            } else {
                process.emit(FakeLogRunner.header)
            }
        }
        let (pipe, _) = try await fixture.connected()
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        try pipe.openLogs(2, #"process == "p1""#)
        #expect(try await pipe.control(2) == .opened(channel: 2, LogsFixture.opened))
        try pipe.openLogs(3, #"process == "p2""#)
        #expect(try await pipe.control(3) == .opened(channel: 3, LogsFixture.opened))
        #expect(await fixture.hub.slotCount("logs/1") == (2, 2))
        try pipe.openHistory(4)
        #expect(try await pipe.control(4) == .opened(channel: 4, LogsFixture.opened))

        try pipe.show(2, id: 1, ShowLines.params())
        #expect(try await pipe.shown(2, id: 1)?.records.map(\.message) == ["m3"])
        try pipe.show(4, id: 2, ShowLines.params())
        #expect(try await pipe.shown(4, id: 2)?.records.map(\.message) == ["m3"])
        #expect(await fixture.hub.slotCount("logs/1") == (2, 2))
        await pipe.disconnect()
        #expect(await fixture.hub.slotCount("logs/1") == (0, 0))
    }

    @Test func aDeviceWithoutTheLogsPermissionCantOpenHistory() async throws {
        let fixture = LogsFixture()
        let (pipe, _) = try await fixture.connected(LogsFixture.plain)
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .refused(channel: 1, DataError(code: .notPermitted, message: "this device may not use logs/1+macos")))
        try pipe.show(1, id: 1, ShowLines.params())
        #expect(try await pipe.response(1, id: 1) == .error(DataError(code: .badChannel, message: "channel 1 has no subscription")))
        await pipe.disconnect()
        #expect(fixture.runner.commands.isEmpty)
    }
}

/// `show` end to end: `BelfryClient` over pinned mutual TLS, answered from the scripted runner.
@Suite(.timeLimit(.minutes(1))) struct LogsShowEndToEndTests {
    @Test func aClientGetsTheNewestRecordsOrATypedRefusal() async throws {
        let fixture = LogsFixture { process in
            if process.predicate == "foo ==" {
                process.end(.exited(64), stderr: "log: Bad predicate")
            } else {
                process.emit(LogLines.lines(1...10))
                process.end(.exited(0))
            }
        }
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: fixture.hub) { server in
            let connection = try await server.client(book).dataConnection()
            let history = try await connection.subscribe(DataOpen(service: "logs", version: 1, topic: LogsService.Topic.history))
            #expect(history.opened == LogsFixture.opened)
            let batch = try await history.request(LogsService.Request.show, params: ShowLines.params(limit: 4), as: LogBatch.self)
            #expect(batch.records.map(\.message) == LogLines.messages(7...10) && batch.dropped == 6)
            do {
                _ = try await history.request(LogsService.Request.show, params: ShowLines.params("foo =="), as: LogBatch.self)
                Issue.record("the request should fail")
            } catch BelfryDataError.requestFailed(let error) {
                #expect(error == DataError(code: .badParams, message: "log: Bad predicate"))
            }
            await history.close()
            connection.close()
        }
        #expect(fixture.runner.commands.map { $0.arguments.first } == ["show", "show"])
    }

    @Test func theInfoListsShowUntilOnlyWithTheLogsServiceAndHelloDoesNot() async throws {
        let fixture = LogsFixture { process in
            process.emit(LogLines.lines(1...10))
            process.end(.exited(0))
        }
        #expect(fixture.hub.capabilities == ["logs/1+macos", ServerCapability.logsShowUntil])
        #expect(!DataHub(services: [HostDataService(reader: FakeHostReader([]))]).capabilities.contains(ServerCapability.logsShowUntil))
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: fixture.hub) { server in
            let info = try await server.client(book).info()
            #expect(info.capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, "logs/1+macos", ServerCapability.logsShowUntil])
            #expect(info.offers(ServerCapability.logsShowUntil))
            let connection = try await server.client(book).dataConnection()
            #expect(connection.hello.capabilities == ["logs/1+macos"])
            let history = try await connection.subscribe(DataOpen(service: "logs", version: 1, topic: LogsService.Topic.history))
            let batch = try await history.request(LogsService.Request.show,
                                                  params: ShowLines.params(until: ShowLines.since(micros: 4), limit: 2), as: LogBatch.self)
            #expect(batch.records.map(\.message) == ["m2", "m3"] && batch.dropped == 1)
            await history.close()
            connection.close()
        }
        #expect(fixture.runner.commands.map(\.arguments).first?.contains("--end") == true)
    }
}

/// The real `/usr/bin/log show` through belfry-host's runner, over the last 2 seconds. Only the
/// answer's shape is checked, never its content.
@Suite(.timeLimit(.minutes(1)), .enabled(if: BelfryHost.userReadsSystemLog()))
struct RealLogShowTests {
    @Test func realLogShowAnswersABatchAndRefusesABadPredicate() async throws {
        let runner = ProcessCommandRunner()
        let hub = DataHub(services: [LogsDataService(runner: runner)], clock: ManualDataClock(), epoch: "epoch-1")
        let devices = InMemoryPairedDeviceStore([PairedDevice(pin: DataFixture.book, name: "book", pairedAt: Date())])
        let pipe = DataPipe(hub, devices: devices, pin: DataFixture.book)
        guard case .hello = try await pipe.take() else { throw DataTestError.noHello }
        try pipe.openHistory(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))

        // `log` runs on a loaded machine, so a refusal names what came back (issue 0088).
        func batch(_ id: UInt32) async throws -> LogBatch? {
            let answer = try await pipe.response(1, id: id)
            guard case .ok(let json) = answer else {
                Issue.record("show \(id) answered \(answer.map { String(describing: $0) } ?? "nothing")")
                return nil
            }
            return try json.decode(LogBatch.self)
        }

        let since = LogTime(Date().addingTimeInterval(-2))
        // A subsystem nothing logs to: even this one process's records over a busy full-suite
        // window can pass maxShowOutputBytes and be refused showTooLarge (issues 0080, 0088).
        let predicate = "processIdentifier == \(getpid()) AND subsystem == \"co.sstools.Belfry.tests.\(UUID().uuidString)\""
        try pipe.show(1, id: 1, LogShowParams(query: .predicate(predicate), since: since, limit: 5))
        guard let latest = try await batch(1) else { return }
        #expect(latest.records.count <= 5)
        #expect(latest.records.allSatisfy { $0.time >= since })
        #expect(latest.records.map(\.time) == latest.records.map(\.time).sorted())

        try pipe.show(1, id: 2, LogShowParams(query: .predicate("foo =="), since: since, limit: 5))
        let refusal = try await pipe.response(1, id: 2)
        guard case .error(let error) = refusal else {
            Issue.record("the bad predicate should be refused, not \(refusal.map { String(describing: $0) } ?? "nothing")")
            return
        }
        #expect(error.code == .badParams)
        #expect(error.message?.contains("Bad predicate") == true)

        // A window that ends a second ago: `log` accepts `--end`, and nothing at or after `until`
        // is answered.
        let now = Date()
        let window = (since: LogTime(now.addingTimeInterval(-3)), until: LogTime(now.addingTimeInterval(-1)))
        try pipe.show(1, id: 3, LogShowParams(query: .predicate(predicate), since: window.since,
                                              until: window.until, limit: 5))
        guard let bounded = try await batch(3) else { return }
        #expect(bounded.records.count <= 5)
        #expect(bounded.records.allSatisfy { $0.time >= window.since && $0.time < window.until })
        #expect(bounded.records.map(\.time) == bounded.records.map(\.time).sorted())
        #expect(runner.runningCount == 0)
        await pipe.disconnect()
    }
}
#endif
