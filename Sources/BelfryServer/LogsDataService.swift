// LogsDataService.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import Synchronization

/// `logs/1+macos` (see `LogsService`): a `stream` subscription runs
/// `/usr/bin/log stream --style ndjson --level <level> --predicate <predicate>` through the
/// injected `CommandRunner`, the predicate one argv element and never parsed here, with an
/// explicit environment. Subscriptions with the same predicate and level share one process,
/// killed when the last leaves and at a hand-off; the hub enforces the plan's limits (2
/// subscriptions per device, 4 processes per server) and paces each subscriber (`DataEventsPlan`).
/// `log` refusing the predicate refuses the open `badParams` with its message. Records from
/// belfry-host's own subsystem are left out unless the predicate names it. `show`, on a `history`
/// or a `stream` channel, runs `log show` (see `LogsShowRequest.swift`). Predicates and records
/// are never logged.
public final class LogsDataService: DataService {
    public let name = DataServiceName.logs
    public let version = LogsService.version
    public var dialect: String? { LogDialect.macOS }
    public var permissions: DevicePermissions { [.controlOwn, .logs] }
    public var maxSubscriptionsPerDevice: Int? { LogsService.maxSubscriptionsPerDevice }
    public var maxSources: Int? { LogsService.maxProcessesPerHost }
    public var features: [String] { [ServerCapability.logsShowUntil] }

    public static let executable = "/usr/bin/log"
    static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
    /// The longest ndjson line read whole; a longer one is dropped and counted.
    static let maxLineBytes = 256 << 10
    /// Lines waiting to be decoded; past it the oldest are dropped and counted.
    static let maxWaitingLines = 4_096
    /// One second of the rate cap: what a subscriber may have queued.
    static let maxQueuedRecords = LogsService.maxRecordsPerSecond
    /// The most of `log`'s refusal relayed to the client.
    static let maxRefusalBytes = 1_024

    let runner: any CommandRunner
    let ownSubsystem: String
    private let readyTimeout: Duration
    let showTimeout: Duration
    let maxShowOutputBytes: Int
    /// `show` requests running now, at most `LogsService.maxShowsPerHost`.
    let shows = Mutex(0)

    /// `ownSubsystem` is left out of streams and history whose predicate doesn't name it.
    public convenience init(runner: any CommandRunner, ownSubsystem: String = BelfryLogging.subsystem) {
        self.init(runner: runner, ownSubsystem: ownSubsystem, readyTimeout: .seconds(10))
    }

    init(runner: any CommandRunner, ownSubsystem: String, readyTimeout: Duration,
         showTimeout: Duration = .seconds(LogsService.showTimeoutSeconds),
         maxShowOutputBytes: Int = LogsService.maxShowOutputBytes) {
        self.runner = runner
        self.ownSubsystem = ownSubsystem
        self.readyTimeout = readyTimeout
        self.showTimeout = showTimeout
        self.maxShowOutputBytes = maxShowOutputBytes
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        switch open.topic {
        case LogsService.Topic.stream:
            return try stream(open)
        case LogsService.Topic.history:
            if let params = open.params, params != .null, params != .object([:]) {
                throw DataError(code: .badParams, message: "history takes no params")
            }
            return .requestsOnly(DataOpened(service: name, version: version, dialect: LogDialect.macOS))
        default:
            throw DataError(code: .unknownRequest, message: "logs/1 topics: stream, history")
        }
    }

    private func stream(_ open: DataOpen) throws(DataError) -> DataSubscriptionPlan {
        let params: LogStreamParams
        do {
            params = try (open.params ?? .null).decode(LogStreamParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {query, level?}")
        }
        if let error = params.validationError(dialect: LogDialect.macOS) { throw error }
        guard case .macOS(let query) = params.query else { throw DataError(code: .unsupportedDialect) }
        let level = params.level ?? LogsService.defaultStreamLevel
        let command = Self.command(predicate: query.predicate, level: level)
        let excludedSubsystem = excluded(query.predicate)
        let runner = self.runner
        let events = DataEventsPlan(batchInterval: .milliseconds(LogsService.batchIntervalMilliseconds),
                                    maxBatchBytes: LogsService.maxBatchBytes, maxRecordsPerSecond: LogsService.maxRecordsPerSecond,
                                    maxQueuedRecords: Self.maxQueuedRecords, readyTimeout: readyTimeout) {
            LogStream.events(runner: runner, command: command, excluding: excludedSubsystem)
        }
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version, dialect: LogDialect.macOS),
                                    source: "\(level)\n\(query.predicate)", events: events)
    }

    /// The subsystem to leave out for `predicate`: our own, unless the predicate names it.
    func excluded(_ predicate: String) -> String? {
        predicate.lowercased().contains(ownSubsystem.lowercased()) ? nil : ownSubsystem
    }

    /// `log stream` for `predicate` at `level`.
    static func command(predicate: String, level: LogLevel) -> CommandSpec {
        CommandSpec(executable: executable,
                    arguments: ["stream", "--style", "ndjson", "--level", level.rawValue, "--predicate", predicate],
                    environment: environment, workingDirectory: "/", timeout: nil,
                    stdoutLimit: maxLineBytes, stderrLimit: maxRefusalBytes)
    }

    /// Before a hand-off: every `log` process is killed and reaped.
    public func stop() async {
        await runner.stop()
    }
}

/// One `log stream` process as a `DataEvents` stream: its first line (`Filtering the log data
/// using ...`) is the first element, empty, so the open is answered only once `log` has accepted
/// the predicate. Lines are decoded off the runner's queue: `onLine` only enqueues.
enum LogStream {
    static func events(runner: any CommandRunner, command: CommandSpec,
                       excluding ownSubsystem: String?) -> AsyncThrowingStream<DataEvents, any Error> {
        AsyncThrowingStream { continuation in
            let lines = LineQueue(limit: LogsDataService.maxWaitingLines)
            let task = Task {
                let run = Task { () -> Result<CommandResult, CommandError> in
                    defer { lines.finish() }
                    do throws(CommandError) {
                        return .success(try await runner.stream(command) { lines.push($0) })
                    } catch {
                        return .failure(error)
                    }
                }
                await withTaskCancellationHandler {
                    let encoder = BelfryJSON.encoder()
                    var started = false
                    while let next = await lines.next() {
                        let (taken, dropped) = next
                        var events = DataEvents(dropped: dropped)
                        for line in taken {
                            if line.truncated {
                                events.dropped = DataEvents.sum(events.dropped, 1)
                                continue
                            }
                            guard let record = MacOSLogEntry.decode(line: line.bytes)?.record(),
                                  !isOwn(record.subsystem, ownSubsystem), let json = try? encoder.encode(record) else { continue }
                            events.records.append(json)
                        }
                        guard !started || events.count > 0 else { continue }
                        started = true
                        continuation.yield(events)
                    }
                    continuation.finish(throwing: ending(await run.value, started: started))
                } onCancel: {
                    run.cancel()
                    lines.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `log` refusing its arguments: `badParams` with its trimmed stderr.
    static func refusal(_ result: CommandResult, status: Int32) -> DataError {
        let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return DataError(code: .badParams, message: message.isEmpty ? "log exited with status \(status)" : message)
    }

    static func isOwn(_ subsystem: String?, _ own: String?) -> Bool {
        guard let subsystem, let own, !own.isEmpty else { return false }
        return subsystem == own || subsystem.hasPrefix(own + ".")
    }

    /// Why the stream ended: before it started, a refusal (`log` refusing the predicate is
    /// `badParams` with its message); after, the end of every subscriber.
    static func ending(_ result: Result<CommandResult, CommandError>, started: Bool) -> any Error {
        switch result {
        case .failure(.spawnFailed(let code)):
            return DataError(code: .failed, message: "the server can't run log (errno \(code))")
        case .failure(.invalidCommand(let why)):
            return DataError(code: .failed, message: "the server can't run log: \(why)")
        case .failure(.interrupted):
            return DataEnded(reason: .failed, message: "the log stream was stopped")
        case .success(let result):
            switch result.outcome {
            case .exited(let status) where status != 0 && !started:
                return refusal(result, status: status)
            case .exited(let status):
                return DataEnded(reason: .failed, message: "log exited with status \(status)")
            case .signaled(let signal):
                return DataEnded(reason: .failed, message: "log was ended by signal \(signal)")
            case .interrupted, .timedOut, .outputCapped:
                return DataEnded(reason: .failed, message: "the log stream was stopped")
            }
        }
    }
}

/// Lines from the runner's queue to the decoder, at most `limit` waiting; past it the oldest are
/// dropped and counted.
final class LineQueue: Sendable {
    private struct State {
        var lines: [CommandOutputLine] = []
        var head = 0
        var dropped: UInt64 = 0
        var finished = false
        var waiter: CheckedContinuation<Void, Never>?

        var waiting: Int { lines.count - head }
        var hasNews: Bool { waiting > 0 || dropped > 0 || finished }
    }

    private let state = Mutex(State())
    let limit: Int

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func push(_ line: CommandOutputLine) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.finished else { return nil }
            state.lines.append(line)
            if state.waiting > limit {
                state.head += 1
                state.dropped = DataEvents.sum(state.dropped, 1)
            }
            if state.head > limit {
                state.lines.removeFirst(state.head)
                state.head = 0
            }
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    /// No more lines; `next` returns what is left, then nil.
    func finish() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    /// Every waiting line and the count dropped since the last call, once there is any; nil
    /// once finished and empty. One caller at a time.
    func next() async -> ([CommandOutputLine], UInt64)? {
        while true {
            let taken = state.withLock { state -> ([CommandOutputLine], UInt64)?? in
                guard state.waiting > 0 || state.dropped > 0 else { return state.finished ? .some(nil) : nil }
                let lines = Array(state.lines[state.head...])
                let dropped = state.dropped
                state.lines.removeAll(keepingCapacity: true)
                state.head = 0
                state.dropped = 0
                return .some((lines, dropped))
            }
            if let taken { return taken }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = state.withLock { state in
                    if state.hasNews { return true }
                    state.waiter = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        }
    }
}
