// LogsShowRequest.swift

import BelfryProtocol
import Foundation
import Synchronization

extension LogsDataService {
    /// `show` on a `history` or `stream` channel: `log show` from `since` to `until` (or now),
    /// keeping the newest `limit` records before `until`. At most `LogsService.maxShowsPerHost`
    /// run at once; each is bounded by `showTimeout` and `maxShowOutputBytes`, and cancelling the
    /// request kills its `log`.
    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        guard request.name == LogsService.Request.show else {
            throw DataError(code: .unknownRequest, message: "logs/1 requests: show")
        }
        let params: LogShowParams
        do {
            params = try (request.params ?? .null).decode(LogShowParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {query, since, until?, limit?, level?}")
        }
        if let error = params.validationError(dialect: LogDialect.macOS) { throw error }
        guard case .macOS(let query) = params.query else { throw DataError(code: .unsupportedDialect) }

        let most = LogsService.maxShowsPerHost
        guard shows.withLock({ running in
            guard running < most else { return false }
            running += 1
            return true
        }) else {
            throw DataError(code: .limit, message: "the server runs at most \(most) log history requests at once; try again when one finishes", reason: DataErrorReason.showBusy)
        }
        defer { shows.withLock { $0 -= 1 } }

        let command = showCommand(predicate: query.predicate, since: params.since, until: params.until,
                                  level: params.level ?? LogsService.defaultStreamLevel)
        let history = LogHistory(since: params.since, until: params.until, limit: params.effectiveLimit,
                                 excluding: excluded(query.predicate), maxOutputBytes: maxShowOutputBytes, maxResponseBytes: LogsService.maxShowResponseBytes)
        let runner = self.runner
        let run = Task { () -> Result<CommandResult, CommandError> in
            do throws(CommandError) {
                return .success(try await runner.stream(command) { history.take($0) })
            } catch {
                return .failure(error)
            }
        }
        history.whenCapped { run.cancel() }
        let result = await withTaskCancellationHandler {
            await run.value
        } onCancel: {
            run.cancel()
        }
        return try answer(result, history)
    }

    /// Requests running now.
    var showsInFlight: Int { shows.withLock { $0 } }

    /// `log show` from `since`'s whole second and, with `until`, to the whole second at or after
    /// it (`log` takes no fraction; `LogHistory` leaves out records before `since` and at or after
    /// `until`), at `level`: `--info` for info, `--info --debug` for debug. `--end @N` reads
    /// records before second N, and whether one at exactly N is included doesn't matter here.
    func showCommand(predicate: String, since: LogTime, until: LogTime? = nil, level: LogLevel) -> CommandSpec {
        var arguments = ["show", "--style", "ndjson", "--start", "@\(Self.floorSeconds(since))"]
        if let until { arguments += ["--end", "@\(Self.ceilingSeconds(until))"] }
        if level == .info || level == .debug { arguments.append("--info") }
        if level == .debug { arguments.append("--debug") }
        arguments += ["--predicate", predicate]
        return CommandSpec(executable: Self.executable, arguments: arguments, environment: Self.environment,
                           workingDirectory: "/", timeout: showTimeout,
                           stdoutLimit: Self.maxLineBytes, stderrLimit: Self.maxRefusalBytes)
    }

    static func floorSeconds(_ time: LogTime) -> Int64 {
        let (seconds, micros) = time.microsecondsSince1970.quotientAndRemainder(dividingBy: 1_000_000)
        return micros < 0 ? seconds - 1 : seconds
    }

    static func ceilingSeconds(_ time: LogTime) -> Int64 {
        let (seconds, micros) = time.microsecondsSince1970.quotientAndRemainder(dividingBy: 1_000_000)
        return micros > 0 ? seconds + 1 : seconds
    }

    private func answer(_ result: Result<CommandResult, CommandError>, _ history: LogHistory) throws(DataError) -> JSONValue {
        let (events, capped) = history.finish()
        let narrower = "ask with a later since or a narrower query"
        switch result {
        case .failure(.spawnFailed(let code)):
            throw DataError(code: .failed, message: "the server can't run log (errno \(code))")
        case .failure(.invalidCommand(let why)):
            throw DataError(code: .failed, message: "the server can't run log: \(why)")
        case .failure(.interrupted):
            throw DataError(code: .failed, message: "the log history was stopped")
        case .success(let result):
            if capped {
                let most = maxShowOutputBytes >= 1 << 20 ? "\(maxShowOutputBytes >> 20) MiB" : "\(maxShowOutputBytes) bytes"
                throw DataError(code: .limit, message: "the log since then is more than \(most); \(narrower)", reason: DataErrorReason.showTooLarge)
            }
            switch result.outcome {
            case .exited(0):
                break
            case .exited(let status):
                throw LogStream.refusal(result, status: status)
            case .signaled(let signal):
                throw DataError(code: .failed, message: "log was ended by signal \(signal)")
            case .timedOut:
                throw DataError(code: .timedOut, message: "log took longer than \(showTimeout.components.seconds) s; \(narrower)")
            case .outputCapped, .interrupted:
                throw DataError(code: .failed, message: "the log history was stopped")
            }
        }
        do {
            return try BelfryJSON.decoder().decode(JSONValue.self, from: events.batchJSON)
        } catch {
            throw DataError(code: .failed)
        }
    }
}

/// What one `log show` keeps: the newest `limit` records at or after `since` and before `until`,
/// within `maxResponseBytes` of JSON, the older ones counted (records outside the window aren't).
/// `take` runs on the runner's queue, one line at a time; decoding there slows `log` down rather
/// than losing anything. Past `maxOutputBytes` read it stops keeping and calls the `whenCapped`
/// handler once.
final class LogHistory: Sendable {
    private struct State {
        var records: [Data] = []
        var head = 0
        var bytes = 0
        var dropped: UInt64 = 0
        var read = 0
        var capped = false
        var onCap: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let since: LogTime
    private let until: LogTime?
    private let limit: Int
    private let ownSubsystem: String?
    private let maxOutputBytes: Int
    private let maxResponseBytes: Int

    init(since: LogTime, until: LogTime? = nil, limit: Int, excluding ownSubsystem: String?, maxOutputBytes: Int,
         maxResponseBytes: Int) {
        self.since = since
        self.until = until
        self.limit = max(1, limit)
        self.ownSubsystem = ownSubsystem
        self.maxOutputBytes = maxOutputBytes
        self.maxResponseBytes = maxResponseBytes
    }

    func take(_ line: CommandOutputLine) {
        let (keep, onCap) = state.withLock { state -> (Bool, (@Sendable () -> Void)?) in
            guard !state.capped else { return (false, nil) }
            state.read += line.bytes.count + 1
            if state.read > maxOutputBytes {
                state.capped = true
                defer { state.onCap = nil }
                return (false, state.onCap)
            }
            if line.truncated {
                state.dropped = DataEvents.sum(state.dropped, 1)
                return (false, nil)
            }
            return (true, nil)
        }
        onCap?()
        guard keep, let record = MacOSLogEntry.decode(line: line.bytes)?.record(), record.time >= since,
              until.map({ record.time < $0 }) ?? true,
              !LogStream.isOwn(record.subsystem, ownSubsystem), let json = try? BelfryJSON.encoder().encode(record) else { return }
        state.withLock { state in
            state.records.append(json)
            state.bytes += json.count
            while state.records.count - state.head > limit || (state.bytes > maxResponseBytes && state.head < state.records.count) {
                state.bytes -= state.records[state.head].count
                state.head += 1
                state.dropped = DataEvents.sum(state.dropped, 1)
            }
            if state.head > limit {
                state.records.removeFirst(state.head)
                state.head = 0
            }
        }
    }

    /// `handler` runs once the output passes the cap, at once if it already has.
    func whenCapped(_ handler: @escaping @Sendable () -> Void) {
        let now = state.withLock { state in
            if state.capped { return true }
            state.onCap = handler
            return false
        }
        if now { handler() }
    }

    /// The records kept, oldest first, with the count left out, and whether the cap was reached.
    func finish() -> (DataEvents, capped: Bool) {
        state.withLock { state in
            state.onCap = nil
            return (DataEvents(records: Array(state.records[state.head...]), dropped: state.dropped), state.capped)
        }
    }
}
