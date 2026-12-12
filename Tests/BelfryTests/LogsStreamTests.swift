// LogsStreamTests.swift

#if os(macOS)
@testable import BelfryClient
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
import Foundation
import Testing

/// A `log stream` stand-in: each `stream` call is a process the test drives, which runs until
/// the test ends it or the runner kills it (cancellation or `stop()`).
final class FakeLogRunner: CommandRunner, @unchecked Sendable {
    final class Process: @unchecked Sendable {
        let command: CommandSpec
        private let onLine: @Sendable (CommandOutputLine) -> Void
        private let lock = NSLock()
        private var outcome: CommandOutcome?
        private var stderr = Data()
        private var waiters: [CheckedContinuation<CommandOutcome, Never>] = []

        init(command: CommandSpec, onLine: @escaping @Sendable (CommandOutputLine) -> Void) {
            self.command = command
            self.onLine = onLine
        }

        var predicate: String { command.arguments.last ?? "" }

        func emit(_ lines: String...) { emit(lines) }

        func emit(_ lines: [String]) {
            for line in lines { onLine(CommandOutputLine(bytes: Data(line.utf8))) }
        }

        func emitTruncated(_ line: String) {
            onLine(CommandOutputLine(bytes: Data(line.utf8), truncated: true))
        }

        /// Ends it as `log` exiting would, or as a kill.
        func end(_ outcome: CommandOutcome, stderr: String = "") {
            let waiting = lock.withLock { () -> [CheckedContinuation<CommandOutcome, Never>]? in
                guard self.outcome == nil else { return nil }
                self.outcome = outcome
                self.stderr = Data(stderr.utf8)
                defer { waiters.removeAll() }
                return waiters
            }
            for waiter in waiting ?? [] { waiter.resume(returning: outcome) }
        }

        /// How it ended, once it has.
        func ended() async -> CommandOutcome {
            await withCheckedContinuation { continuation in
                let done = lock.withLock { () -> CommandOutcome? in
                    if let outcome { return outcome }
                    waiters.append(continuation)
                    return nil
                }
                if let done { continuation.resume(returning: done) }
            }
        }

        var result: CommandResult {
            lock.withLock { CommandResult(outcome: outcome ?? .interrupted, stderr: stderr) }
        }
    }

    static let header = #"Filtering the log data using "process == "app"""#

    private let lock = NSLock()
    private var all: [Process] = []
    private var live: [ObjectIdentifier: Process] = [:]
    private var stops = 0
    let started: AsyncStream<Process>
    private let startedSink: AsyncStream<Process>.Continuation
    private let onStart: @Sendable (Process) -> Void

    /// `onStart` is what a new process does first; by default it prints `log`'s header.
    init(onStart: @escaping @Sendable (Process) -> Void = { $0.emit(FakeLogRunner.header) }) {
        self.onStart = onStart
        (started, startedSink) = AsyncStream.makeStream()
    }

    var commands: [CommandSpec] { lock.withLock { all.map(\.command) } }
    var stopCount: Int { lock.withLock { stops } }

    func run(_ command: CommandSpec) async throws(CommandError) -> CommandResult {
        throw .invalidCommand("logs/1 only streams")
    }

    func stream(_ command: CommandSpec, onLine: @escaping @Sendable (CommandOutputLine) -> Void) async throws(CommandError) -> CommandResult {
        let process = Process(command: command, onLine: onLine)
        lock.withLock {
            all.append(process)
            live[ObjectIdentifier(process)] = process
        }
        startedSink.yield(process)
        onStart(process)
        _ = await withTaskCancellationHandler {
            await process.ended()
        } onCancel: {
            process.end(.interrupted)
        }
        lock.withLock { live[ObjectIdentifier(process)] = nil }
        return process.result
    }

    func stop() async {
        let running = lock.withLock {
            stops += 1
            return Array(live.values)
        }
        for process in running { process.end(.interrupted) }
        for process in running { _ = await process.ended() }
    }
}

enum LogLines {
    static let predicate = #"process == "app""#

    /// One `log stream --style ndjson` line for record `n`, message `m<n>` unless given.
    static func line(_ n: Int, subsystem: String = "com.example.app", message: String? = nil) -> String {
        let micros = String(format: "%06d", n % 1_000_000)
        return #"{"eventType":"logEvent","messageType":"Default","timestamp":"2026-12-10 07:43:54.\#(micros)-0800","subsystem":"\#(subsystem)","category":"general","processImagePath":"/usr/bin/app","processID":42,"eventMessage":"\#(message ?? "m\(n)")"}"#
    }

    static func lines(_ range: ClosedRange<Int>) -> [String] { range.map { line($0) } }

    static func messages(_ range: ClosedRange<Int>) -> [String] { range.map { "m\($0)" } }
}

struct LogsFixture {
    static let book = DataFixture.book
    static let pad = KeyPin(hex: String(repeating: "e", count: 64))
    static let desk = KeyPin(hex: String(repeating: "f", count: 64))
    /// controlOwn without `logs`.
    static let plain = KeyPin(hex: String(repeating: "a", count: 64))
    static let ownSubsystem = "co.sstools.Belfry.test"

    let clock = ManualDataClock()
    let runner: FakeLogRunner
    let service: LogsDataService
    let devices = InMemoryPairedDeviceStore([
        PairedDevice(pin: book, name: "book", pairedAt: Date()),
        PairedDevice(pin: pad, name: "pad", pairedAt: Date()),
        PairedDevice(pin: desk, name: "desk", pairedAt: Date()),
        PairedDevice(pin: plain, name: "plain", pairedAt: Date(), permissions: [.controlOwn]),
    ])
    let hub: DataHub

    init(maxShowOutputBytes: Int = LogsService.maxShowOutputBytes, onStart: (@Sendable (FakeLogRunner.Process) -> Void)? = nil) {
        runner = onStart.map { FakeLogRunner(onStart: $0) } ?? FakeLogRunner()
        service = LogsDataService(runner: runner, ownSubsystem: Self.ownSubsystem, readyTimeout: .seconds(10),
                                  maxShowOutputBytes: maxShowOutputBytes)
        hub = DataHub(services: [service], clock: clock, epoch: "epoch-1")
    }

    /// Connects and reads `hello`.
    func connected(_ pin: KeyPin = Self.book, holdAfter: Int? = nil) async throws -> (DataPipe, DataHello) {
        let pipe = DataPipe(hub, devices: devices, pin: pin, holdAfter: holdAfter)
        guard case .hello(let hello) = try await pipe.take() else { throw DataTestError.noHello }
        return (pipe, hello)
    }

    /// Returns once the stream for `predicate` at `level` has taken `count` records.
    func waitForRecords(_ count: Int, _ predicate: String = LogLines.predicate, level: LogLevel = .default) async {
        await hub.waitForEvents(count, service: "logs/1", source: "\(level)\n\(predicate)")
    }

    static let opened = DataOpened(service: "logs", version: 1, dialect: "macos")
}

extension DataPipe {
    func openLogs(_ channel: UInt32, _ predicate: String = LogLines.predicate, level: LogLevel? = nil,
                  topic: String = "stream") throws {
        let params = try JSONValue(encoding: LogStreamParams(query: .predicate(predicate), level: level))
        try send(.open(channel: channel, DataOpen(service: "logs", version: 1, topic: topic, params: params)))
    }

    /// The next `events` frame on `channel`: its seq, batch and size.
    func batch(_ channel: UInt32) async throws -> (seq: UInt64, batch: LogBatch, bytes: Int)? {
        let frame = try await take {
            if case .events(channel, _, _) = $0 { true } else { false }
        }
        guard case .events(_, let seq, let json) = frame else { return nil }
        return (seq, try BelfryJSON.decoder().decode(LogBatch.self, from: json), json.count)
    }

    /// Sends a request on `channel` and returns its response; frames are read in order, so
    /// every frame sent before it has been handled.
    func barrier(_ channel: UInt32, id: UInt32 = 99) async throws -> DataResponse? {
        try send(.request(channel: channel, requestID: id, DataRequest(name: "ping")))
        guard case .response(_, _, let response) = try await take({
            if case .response(channel, id, _) = $0 { true } else { false }
        }) else { return nil }
        return response
    }
}

@Suite(.timeLimit(.minutes(1))) struct LogsStreamTests {
    typealias Process = FakeLogRunner.Process

    @Test func aStreamRunsLogWithThePredicateAsOneArgumentAndBatchesRecords() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, hello) = try await fixture.connected()
        #expect(hello.capabilities == ["logs/1+macos"])
        let predicate = #"subsystem == "com.example.app" AND eventMessage CONTAINS "a b; $(rm -rf /) `x` 'y'""#
        try pipe.openLogs(1, predicate, level: .info)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let process = try #require(await starts.next())
        #expect(process.command == CommandSpec(
            executable: "/usr/bin/log",
            arguments: ["stream", "--style", "ndjson", "--level", "info", "--predicate", predicate],
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"], workingDirectory: "/", timeout: nil,
            stdoutLimit: LogsDataService.maxLineBytes, stderrLimit: LogsDataService.maxRefusalBytes))

        // The first record goes out at once, as seq 1.
        process.emit(LogLines.line(1))
        let first = try #require(try await pipe.batch(1))
        #expect(first.seq == 1 && first.batch.dropped == 0)
        #expect(first.batch.records == [LogRecord(time: try #require(LogTime("2026-12-10 07:43:54.000001-0800")), level: .default,
                                                  subsystem: "com.example.app", category: "general", process: "app", pid: 42,
                                                  message: "m1")])

        // Later ones wait for the batch interval and go out together.
        process.emit(LogLines.lines(2...4))
        await fixture.waitForRecords(4, predicate, level: .info)
        #expect(await fixture.clock.sleepers() == [.milliseconds(100)])
        fixture.clock.advance(by: .milliseconds(100))
        let second = try #require(try await pipe.batch(1))
        #expect(second.seq == 2 && second.batch.records.map(\.message) == LogLines.messages(2...4))

        // Disconnecting kills the process.
        await pipe.disconnect()
        #expect(await process.ended() == .interrupted)
        #expect(await fixture.hub.producerCount == 0)
        #expect(await fixture.hub.slotCount("logs/1") == (0, 0))
    }

    @Test func batchesHoldAtMostTwentyRecordsAnd64KiB() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let process = try #require(await starts.next())
        process.emit(LogLines.line(0))
        #expect(try await pipe.batch(1)?.batch.records.count == 1)

        // 200 records a second in 100 ms batches: 20 a batch.
        process.emit(LogLines.lines(1...50))
        await fixture.waitForRecords(51)
        var seq: UInt64 = 1
        for range in [1...20, 21...40, 41...50] {
            fixture.clock.advance(by: .milliseconds(100))
            let next = try #require(try await pipe.batch(1))
            seq += 1
            #expect(next.seq == seq && next.batch.dropped == 0)
            #expect(next.batch.records.map(\.message) == LogLines.messages(range))
        }

        // Messages are cut to 8 KiB; as many of them as fit in 64 KiB go in a batch, the rest wait.
        let long = String(repeating: "x", count: 10_000)
        process.emit((51...60).map { LogLines.line($0, message: long) })
        await fixture.waitForRecords(61)
        var received = 0
        var sizes: [Int] = []
        while received < 10 {
            fixture.clock.advance(by: .milliseconds(100))
            let next = try #require(try await pipe.batch(1))
            #expect(next.bytes <= LogsService.maxBatchBytes && next.batch.dropped == 0)
            #expect(next.batch.records.allSatisfy { $0.message.utf8.count == LogsService.maxMessageBytes && $0.messageTruncated == true })
            received += next.batch.records.count
            sizes.append(next.batch.records.count)
        }
        #expect(received == 10 && sizes.count == 2 && sizes[0] == 7)
        await pipe.disconnect()
    }

    @Test func aFullQueueDropsTheOldestAndCountsThem() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let process = try #require(await starts.next())
        process.emit(LogLines.line(0))
        #expect(try await pipe.batch(1)?.batch.records.count == 1)

        // A subscriber queues one second's worth (200); a cut line and a record too large for any
        // batch are dropped and counted too.
        process.emit(LogLines.lines(1...250))
        process.emitTruncated(LogLines.line(251))
        process.emit(LogLines.line(252, subsystem: String(repeating: "s", count: 70_000)))
        await fixture.waitForRecords(253)
        var messages: [String] = []
        var dropped: UInt64 = 0
        for round in 0..<10 {
            fixture.clock.advance(by: .milliseconds(100))
            let next = try #require(try await pipe.batch(1))
            #expect(next.seq == UInt64(round + 2))
            #expect(next.batch.dropped == (round == 0 ? 52 : 0))
            messages += next.batch.records.map(\.message)
            dropped += next.batch.dropped
        }
        #expect(messages == LogLines.messages(51...250))
        #expect(UInt64(messages.count) + dropped == 252)
        await pipe.disconnect()
    }

    @Test func pausingDropsAndCountsUntilResume() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let process = try #require(await starts.next())
        process.emit(LogLines.line(0))
        #expect(try await pipe.batch(1)?.seq == 1)

        // Queued records are dropped at the pause, and those that arrive while paused.
        process.emit(LogLines.lines(1...3))
        await fixture.waitForRecords(4)
        try pipe.send(.pause(channel: 1))
        #expect(try await pipe.barrier(1) == .error(DataError(code: .unknownRequest, message: "logs/1 requests: show")))
        process.emit(LogLines.lines(4...5))
        await fixture.waitForRecords(6)
        fixture.clock.advance(by: .milliseconds(100))

        // Resuming sends the count, in an empty batch since nothing else waits.
        try pipe.send(.resume(channel: 1))
        let resumed = try #require(try await pipe.batch(1))
        #expect(resumed.seq == 2 && resumed.batch.records.isEmpty && resumed.batch.dropped == 5)
        process.emit(LogLines.line(6))
        await fixture.waitForRecords(7)
        fixture.clock.advance(by: .milliseconds(100))
        let next = try #require(try await pipe.batch(1))
        #expect(next.seq == 3 && next.batch.records.map(\.message) == ["m6"] && next.batch.dropped == 0)
        await pipe.disconnect()
    }

    @Test func aSlowConnectionMergesBatchesDropsTheOldestAndCountsAPause() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        // hello, opened and the first batch go out; the second batch's send is held.
        let (pipe, _) = try await fixture.connected(holdAfter: 3)
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let process = try #require(await starts.next())
        process.emit(LogLines.line(0))
        #expect(try await pipe.batch(1)?.batch.records.count == 1)
        process.emit(LogLines.lines(1...20))
        await fixture.waitForRecords(21)
        fixture.clock.advance(by: .milliseconds(100))
        await pipe.transport.waitUntilHeld()

        // Three full batches of long records; the first two merge behind the held one, over 64 KiB.
        let long = String(repeating: "x", count: 10_000)
        process.emit((21...41).map { LogLines.line($0, message: long) })
        await fixture.waitForRecords(42)
        for step in 2...3 {
            fixture.clock.advance(by: .milliseconds(100))
            _ = await fixture.clock.sleepers { $0 == [.milliseconds(100 * step + 100)] }
        }

        // Pausing drops the waiting batch and the producer's queue; resuming sends the count. A
        // second channel's start and stop show each frame has been handled.
        try pipe.send(.pause(channel: 1))
        try pipe.openLogs(2, #"process == "other""#)
        let other = try #require(await starts.next())
        try pipe.send(.resume(channel: 1))
        try pipe.send(.close(channel: 2))
        #expect(await other.ended() == .interrupted)
        fixture.clock.advance(by: .milliseconds(100))

        pipe.transport.release()
        var messages = ["m0"]
        var dropped: UInt64 = 0
        var seq: UInt64 = 1
        while UInt64(messages.count) + dropped < 42 {
            let next = try #require(try await pipe.batch(1))
            #expect(next.seq > seq && next.bytes <= LogsService.maxBatchBytes)
            seq = next.seq
            messages += next.batch.records.map(\.message)
            dropped += next.batch.dropped
        }
        #expect(messages == ["m0"] + LogLines.messages(1...20))
        #expect(dropped == 21)
        await pipe.disconnect()
    }

    @Test func identicalQueriesShareOneProcessUntilTheLastLeaves() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (book, _) = try await fixture.connected()
        let (pad, _) = try await fixture.connected(LogsFixture.pad)
        try book.openLogs(1)
        #expect(try await book.control(1) == .opened(channel: 1, LogsFixture.opened))
        let shared = try #require(await starts.next())
        try pad.openLogs(1)
        #expect(try await pad.control(1) == .opened(channel: 1, LogsFixture.opened))
        // Another level is another query.
        try book.openLogs(2, level: .info)
        #expect(try await book.control(2) == .opened(channel: 2, LogsFixture.opened))
        let info = try #require(await starts.next())
        #expect(fixture.runner.commands.map { $0.arguments[4] } == ["default", "info"])
        #expect(await fixture.hub.producerCount == 2)

        shared.emit(LogLines.line(1))
        #expect(try await book.batch(1)?.batch.records.map(\.message) == ["m1"])
        #expect(try await pad.batch(1)?.batch.records.map(\.message) == ["m1"])

        // One subscriber leaving keeps the process for the other.
        try book.send(.close(channel: 1))
        #expect(try await book.barrier(1) == .error(DataError(code: .badChannel, message: "channel 1 has no subscription")))
        shared.emit(LogLines.line(2))
        await fixture.waitForRecords(2)
        fixture.clock.advance(by: .milliseconds(100))
        #expect(try await pad.batch(1)?.batch.records.map(\.message) == ["m2"])

        // The last one leaving kills it; the other query's process runs on.
        try pad.send(.close(channel: 1))
        #expect(await shared.ended() == .interrupted)
        #expect(try await pad.barrier(1) == .error(DataError(code: .badChannel, message: "channel 1 has no subscription")))
        #expect(await fixture.hub.producerCount == 1)
        await book.disconnect()
        #expect(await info.ended() == .interrupted)
        await pad.disconnect()
        #expect(fixture.runner.commands.count == 2)
    }

    @Test func twoSubscriptionsPerDeviceAndFourProcessesPerServer() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        func query(_ n: Int) -> String { #"process == "p\#(n)""# }
        func refusal(_ pipe: DataPipe, _ channel: UInt32) async throws -> DataError? {
            guard case .refused(_, let error) = try await pipe.control(channel) else { return nil }
            return error
        }

        let (book, _) = try await fixture.connected()
        try book.openLogs(1, query(1))
        #expect(try await book.control(1) == .opened(channel: 1, LogsFixture.opened))
        try book.openLogs(2, query(2))
        #expect(try await book.control(2) == .opened(channel: 2, LogsFixture.opened))
        // A third, even one that would share, and one on the device's other connection, are refused.
        try book.openLogs(3, query(1))
        #expect(try await refusal(book, 3) == DataError(code: .limit, message: "at most 2 logs/1 subscriptions per device; close one first",
                                                                 reason: DataErrorReason.perDevice))
        let (bookAgain, _) = try await fixture.connected()
        try bookAgain.openLogs(1, query(3))
        #expect(try await refusal(bookAgain, 1)?.code == .limit)

        let (pad, _) = try await fixture.connected(LogsFixture.pad)
        try pad.openLogs(1, query(3))
        #expect(try await pad.control(1) == .opened(channel: 1, LogsFixture.opened))
        try pad.openLogs(2, query(4))
        #expect(try await pad.control(2) == .opened(channel: 2, LogsFixture.opened))
        let (desk, _) = try await fixture.connected(LogsFixture.desk)
        try desk.openLogs(1, query(5))
        #expect(try await refusal(desk, 1) == DataError(
            code: .limit,
            message: "the server runs at most 4 distinct logs/1 streams at once; subscribe to one already running or wait for one to close",
            reason: DataErrorReason.perHost))
        // A query already running needs no new process.
        try desk.openLogs(1, query(1))
        #expect(try await desk.control(1) == .opened(channel: 1, LogsFixture.opened))
        #expect(fixture.runner.commands.count == 4)

        // Once one stops, another may start.
        var processes: [Process] = []
        for _ in 0..<4 { processes.append(try #require(await starts.next())) }
        try pad.send(.close(channel: 2))
        #expect(await processes[3].ended() == .interrupted)
        try desk.openLogs(2, query(5))
        #expect(try await desk.control(2) == .opened(channel: 2, LogsFixture.opened))
        #expect(fixture.runner.commands.count == 5)
        #expect(await fixture.hub.slotCount("logs/1") == (5, 4))

        for pipe in [book, bookAgain, pad, desk] { await pipe.disconnect() }
        #expect(await fixture.hub.slotCount("logs/1") == (0, 0))
        #expect(await fixture.hub.producerCount == 0)
    }

    @Test func aDeviceWithoutTheLogsPermissionIsNotOfferedOrServed() async throws {
        let fixture = LogsFixture()
        let (pipe, hello) = try await fixture.connected(LogsFixture.plain)
        #expect(hello.capabilities.isEmpty)
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .refused(channel: 1, DataError(code: .notPermitted, message: "this device may not use logs/1+macos")))
        await pipe.disconnect()
        #expect(fixture.runner.commands.isEmpty)
    }

    @Test func badParamsAreRefusedBeforeAnythingRuns() async throws {
        let fixture = LogsFixture()
        let (pipe, _) = try await fixture.connected()
        func refusal(_ open: DataOpen) async throws -> DataErrorCode? {
            try pipe.send(.open(channel: 1, open))
            guard case .refused(_, let error) = try await pipe.control(1) else { return nil }
            return error.code
        }
        func logsOpen(_ params: JSONValue?, topic: String = "stream") -> DataOpen {
            DataOpen(service: "logs", version: 1, topic: topic, params: params)
        }
        func stream(_ query: LogQuery, _ level: LogLevel? = nil) throws -> JSONValue {
            try JSONValue(encoding: LogStreamParams(query: query, level: level))
        }

        #expect(try await refusal(logsOpen(.object(["query": .null]), topic: "history")) == .badParams)
        #expect(try await refusal(logsOpen(nil, topic: "tail")) == .unknownRequest)
        #expect(try await refusal(logsOpen(nil)) == .badParams)
        #expect(try await refusal(logsOpen(.object(["query": .object([:])]))) == .badParams)
        #expect(try await refusal(logsOpen(try stream(.predicate(" \n")))) == .badParams)
        #expect(try await refusal(logsOpen(try stream(.predicate(String(repeating: "a", count: 2_049))))) == .badParams)
        #expect(try await refusal(logsOpen(try stream(.journald(JournaldLogQuery(unit: "ssh.service"))))) == .unsupportedDialect)
        #expect(try await refusal(logsOpen(try stream(.predicate(#"eventMessage CONTAINS "x""#), .debug))) == .badParams)
        #expect(try await refusal(logsOpen(try stream(.predicate(LogLines.predicate), .fault))) == .badParams)
        #expect(fixture.runner.commands.isEmpty)

        // debug is allowed once the predicate names a process.
        try pipe.openLogs(1, level: .debug)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        #expect(fixture.runner.commands.first?.arguments[4] == "debug")
        await pipe.disconnect()
    }

    @Test func logRefusingThePredicateRefusesTheOpenWithItsMessage() async throws {
        let refusal = #"log: Bad predicate (Unable to parse the format string "FUNCTION(1)"): FUNCTION(1)"#
        let fixture = LogsFixture { process in
            if process.predicate.contains("FUNCTION") {
                process.end(.exited(64), stderr: refusal + "\n")
            } else {
                process.emit(FakeLogRunner.header)
            }
        }
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1, "FUNCTION(1)")
        #expect(try await pipe.control(1) == .refused(channel: 1, DataError(code: .badParams, message: refusal)))
        #expect(await fixture.hub.producerCount == 0)
        #expect(await fixture.hub.slotCount("logs/1") == (0, 0))

        // The channel and the slot are free again.
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        await pipe.disconnect()
    }

    @Test func aStreamThatNeverStartsIsRefusedTimedOutAndKilled() async throws {
        let fixture = LogsFixture { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1)
        let process = try #require(await starts.next())
        #expect(await fixture.clock.sleepers() == [.seconds(10)])
        fixture.clock.advance(by: .seconds(10))
        #expect(try await pipe.control(1) == .refused(channel: 1, DataError(code: .timedOut, message: "the stream didn't start in time")))
        #expect(await process.ended() == .interrupted)
        await pipe.disconnect()
    }

    @Test func closingAndHandOffKillTheProcess() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let first = try #require(await starts.next())
        try pipe.send(.close(channel: 1))
        #expect(await first.ended() == .interrupted)

        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let second = try #require(await starts.next())
        await fixture.hub.handOff()
        #expect(await pipe.transport.closed() == 1013)
        #expect(await second.ended() == .interrupted)
        #expect(fixture.runner.stopCount == 1)
        #expect(await fixture.hub.producerCount == 0)
        #expect(await fixture.hub.slotCount("logs/1") == (0, 0))
    }

    @Test func belfrysOwnRecordsAreLeftOutUnlessThePredicateNamesThem() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let (pipe, _) = try await fixture.connected()
        try pipe.openLogs(1)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        let any = try #require(await starts.next())
        any.emit(LogLines.line(1, subsystem: LogsFixture.ownSubsystem), LogLines.line(2, subsystem: LogsFixture.ownSubsystem + ".web"),
                 LogLines.line(3, subsystem: LogsFixture.ownSubsystem + "x"))
        #expect(try await pipe.batch(1)?.batch.records.map(\.message) == ["m3"])

        let own = #"subsystem == "co.sstools.Belfry.test""#
        try pipe.openLogs(2, own)
        #expect(try await pipe.control(2) == .opened(channel: 2, LogsFixture.opened))
        let named = try #require(await starts.next())
        named.emit(LogLines.line(5, subsystem: LogsFixture.ownSubsystem))
        #expect(try await pipe.batch(2)?.batch.records.map(\.message) == ["m5"])

        // log exiting after the start ends the subscription.
        named.end(.exited(0))
        #expect(try await pipe.control(2) == .ended(channel: 2, DataEnded(reason: .failed, message: "log exited with status 0")))
        await pipe.disconnect()
    }
}

/// `logs/1` end to end: `BelfryClient` streams over pinned mutual TLS from the scripted runner.
@Suite(.timeLimit(.minutes(1))) struct LogsStreamEndToEndTests {
    @Test func aClientGetsEveryRecordOrItsCountInDropped() async throws {
        let fixture = LogsFixture()
        var starts = fixture.runner.started.makeAsyncIterator()
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: fixture.hub) { server in
            let connection = try await server.client(book).dataConnection()
            #expect(connection.capabilities == [DataCapability(name: "logs", major: 1, dialect: "macos")])
            let subscription = try await connection.subscribe(service: "logs", version: 1, topic: "stream",
                                                              params: LogStreamParams(query: .predicate(LogLines.predicate)),
                                                              as: LogBatch.self)
            #expect(subscription.opened == LogsFixture.opened)
            let process = try #require(await starts.next())
            var updates = subscription.makeAsyncIterator()
            process.emit(LogLines.line(0))
            let first = try #require(try await updates.next())
            #expect(first.kind == .events && first.seq == 1 && first.epoch == "epoch-1")

            process.emit(LogLines.lines(1...250))
            await fixture.waitForRecords(251)
            var messages = first.value.records.map(\.message)
            var dropped = first.value.dropped
            var seq = first.seq
            while UInt64(messages.count) + dropped < 251 {
                fixture.clock.advance(by: .milliseconds(100))
                let update = try #require(try await updates.next())
                #expect(update.kind == .events && update.seq > seq)
                seq = update.seq
                messages += update.value.records.map(\.message)
                dropped += update.value.dropped
            }
            #expect(messages == ["m0"] + LogLines.messages(51...250))
            #expect(dropped == 50)

            await subscription.close()
            #expect(await process.ended() == .interrupted)
            connection.close()
        }
    }

    @Test func logRefusingThePredicateIsATypedRefusal() async throws {
        let fixture = LogsFixture { $0.end(.exited(64), stderr: "log: Bad predicate") }
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: fixture.hub) { server in
            let connection = try await server.client(book).dataConnection()
            do {
                _ = try await connection.subscribe(service: "logs", version: 1, topic: "stream",
                                                   params: LogStreamParams(query: .predicate("foo ==")), as: LogBatch.self)
                Issue.record("the open should be refused")
            } catch BelfryDataError.refused(let error) {
                #expect(error == DataError(code: .badParams, message: "log: Bad predicate"))
            }
            connection.close()
        }
    }
}

/// The real `/usr/bin/log`, through belfry-host's runner: it starts (prints its header) for a
/// valid predicate, refuses a bad one in its own process, and is reaped at a hand-off. Needs a
/// user who may read the log (an admin); nothing here waits on a log message arriving.
@Suite(.timeLimit(.minutes(1)), .enabled(if: BelfryHost.userReadsSystemLog()))
struct RealLogStreamTests {
    @Test func realLogStartsRefusesABadPredicateAndIsReapedAtAHandOff() async throws {
        let runner = ProcessCommandRunner()
        let hub = DataHub(services: [LogsDataService(runner: runner)], clock: ManualDataClock(), epoch: "epoch-1")
        let devices = InMemoryPairedDeviceStore([PairedDevice(pin: DataFixture.book, name: "book", pairedAt: Date())])
        let pipe = DataPipe(hub, devices: devices, pin: DataFixture.book)
        guard case .hello = try await pipe.take() else { throw DataTestError.noHello }

        try pipe.openLogs(1, #"process == "belfry-no-such-process" AND eventMessage CONTAINS "a; $(b)""#)
        #expect(try await pipe.control(1) == .opened(channel: 1, LogsFixture.opened))
        #expect(runner.runningCount == 1)

        try pipe.openLogs(2, "foo ==")
        guard case .refused(_, let error) = try await pipe.control(2) else {
            Issue.record("the bad predicate should be refused")
            return
        }
        #expect(error.code == .badParams)
        #expect(error.message?.contains("Bad predicate") == true)

        await hub.handOff()
        #expect(await pipe.transport.closed() == 1013)
        #expect(runner.runningCount == 0)
    }
}
#endif
