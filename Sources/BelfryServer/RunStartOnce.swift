// RunStartOnce.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// A run start (issue 0239) or slot restart (issue 0251, `slot` set) remembered by caller and
/// `requestID`, as the starts file and a hand-off keep it. Exactly one of `response` (a start's),
/// `restarted` (a restart's) and `failure` is set once it answered; none while it is `pending`: its
/// terminals may have been created and typed into, and no answer was recorded. In memory and in a
/// hand-off a start's answer holds terminal secrets, the arrangement and the slots' commands (never
/// logged); the file never does.
public struct RememberedRunStart: Codable, Sendable, Equatable {
    /// `CreateOnce.callerKey`: a device by its key hash, a local client by its name.
    public var caller: String
    public var requestID: String
    /// Seconds since it was remembered, when it was exported or saved.
    public var age: TimeInterval
    public var projectId: String
    /// The run the start was making; set before its terminals were created.
    public var runID: String?
    public var response: RunStartResponse?
    /// A start that created terminals but couldn't store its run: its `500 internal` message.
    public var failure: String?
    /// The slot a restart restarted; nil for a start. Restarts and starts never share a key.
    public var slot: String?
    /// A restart's answer.
    public var restarted: RunStatus?

    public init(caller: String, requestID: String, age: TimeInterval, projectId: String, runID: String? = nil,
                response: RunStartResponse? = nil, failure: String? = nil, slot: String? = nil, restarted: RunStatus? = nil) {
        self.caller = caller
        self.requestID = requestID
        self.age = age
        self.projectId = projectId
        self.runID = runID
        self.response = response
        self.failure = failure
        self.slot = slot
        self.restarted = restarted
    }

    public var isPending: Bool { response == nil && restarted == nil && failure == nil }

    /// At most one answer, and of its own kind.
    var isWellFormed: Bool {
        [response != nil, restarted != nil, failure != nil].count(where: { $0 }) <= 1
            && (slot == nil ? restarted == nil : response == nil)
    }

    var key: StartKey { StartKey(caller: caller, requestID: requestID, restart: slot != nil) }
}

/// `project-run-starts.json`: the remembered starts and restarts, each `age` as of `savedAt` (wall
/// clock). Restarts have their own key, so an image before them ignores them.
struct StoredRunStarts: Codable {
    var version: Int
    var savedAt: Date
    var starts: [RememberedRunStart]
    var restarts: [RememberedRunStart]?
}

struct StartKey: Hashable, Sendable {
    var caller: String
    var requestID: String
    /// A slot restart's id (issue 0251): never the same request as a start with that id.
    var restart = false
}

/// What a remembered request answered.
enum RunOnceAnswer: Sendable {
    case started(RunStartResponse)
    case restarted(RunStatus)
}

struct StartEntry {
    let serial: UInt64
    /// The request under way in this process; nil once it answered, and for one restored.
    var task: Task<RunOnceAnswer, any Error>?
    /// When `remembered` was set, by the store's clock.
    var madeAt: Date?
    var remembered: RememberedRunStart?
}

/// Starts safe to repeat (issue 0239). A start with a `requestID` runs once per caller and id: a
/// repeat while it runs waits for it and gets its answer, failure included; a repeat after it
/// gets the answer it gave, kept for `CreateRequestID.window` after it was made and among the
/// newest `CreateRequestID.maxRemembered`. A start that failed before creating anything is
/// forgotten, so a repeat tries again; one that created terminals and then couldn't store its run
/// keeps its `500`.
///
/// The answers are written to `project-run-starts.json` beside the runs (0600, replaced
/// atomically by rename) without the terminals' secrets, the run's `arrangement` or any slot's
/// `command` (a command may hold a secret), so a repeat answered from the file after a restart has
/// each result's `terminal`, the arrangement and the commands left out; in memory and in a hand-off
/// (an unlinked file) they stay whole. Loading, every write and every end drop expired entries from
/// the file. Order: a start writes a `pending` entry
/// naming its new run's id before it creates any terminal (it refuses with `500` and creates
/// nothing if it can't), stores the run, then writes its answer. So a server that stops at any
/// point after its terminals may have been typed into finds the entry when it starts again: a
/// repeat of a `pending` start whose run was stored answers that run (`started`, no `results`), one
/// whose run wasn't is refused `409 interrupted`. Neither starts or types anything.
///
/// Slot restarts with a `requestID` (issue 0251) are remembered the same way, under their own keys
/// and in the file's `restarts`: the pending entry is written before the restart creates its
/// terminal, the answer is its `RunStatus` (no secrets), and a repeat of a `pending` restart after a
/// server restart is refused `409 interrupted`. Starts and restarts share the limit.
///
/// Times are the store's wall clock (`now`); a restart measures its gap by the wall clock too,
/// from the file's `savedAt` (never negative), and a hand-off by the monotonic clock.
extension RunStore {
    public static let startsFileName = "project-run-starts.json"
    static let startsFormatVersion = 1

    public func start(_ projectId: String, _ request: RunStartRequest, for caller: RunCaller) async throws -> RunStartResponse {
        guard let requestID = request.requestID else { return try await startRun(projectId, request, for: caller, once: nil) }
        let key = try onceKey(requestID, restart: false, for: caller)
        let answer = try await once(key, projectId: projectId, slot: nil, for: caller) {
            .started(try await self.startRun(projectId, request, for: caller, once: key))
        }
        guard case .started(let response) = answer else { throw RunStoreError.failed("the remembered start has no answer") }
        return response
    }

    /// Restarts a slot (issue 0251): with a `requestID`, once per caller and id, as `start`.
    public func restart(_ projectId: String, slot: String, _ request: RunRestartRequest, for caller: RunCaller) async throws -> RunStatus {
        guard let requestID = request.requestID else { return try await restartSlot(projectId, slot: slot, request, for: caller, once: nil) }
        let key = try onceKey(requestID, restart: true, for: caller)
        let answer = try await once(key, projectId: projectId, slot: slot, for: caller) {
            .restarted(try await self.restartSlot(projectId, slot: slot, request, for: caller, once: key))
        }
        guard case .restarted(let status) = answer else { throw RunStoreError.failed("the remembered restart has no answer") }
        return status
    }

    private func onceKey(_ requestID: String, restart: Bool, for caller: RunCaller) throws -> StartKey {
        if let problem = CreateRequestID.problem(with: requestID) { throw RunStoreError.invalid(problem) }
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not start terminals") }
        forgetExpiredStarts()
        return StartKey(caller: CreateOnce.callerKey(caller.identity), requestID: requestID, restart: restart)
    }

    private func once(_ key: StartKey, projectId: String, slot: String?, for caller: RunCaller,
                      _ work: @escaping @Sendable () async throws -> RunOnceAnswer) async throws -> RunOnceAnswer {
        let what = key.restart ? "restart" : "start"
        if let entry = starts[key] {
            onStartRepeat?()
            Self.logger.notice("runs: a \(what, privacy: .public) was repeated; answering the first")
            if let task = entry.task { return try await task.value }
            return try await answer(entry.remembered, for: caller)
        }
        makeRoomForStart()
        startSerial += 1
        let mine = startSerial
        let task = Task { try await work() }
        starts[key] = StartEntry(serial: mine, task: task)
        do {
            let answer = try await task.value
            if starts[key]?.serial == mine {
                let projectKey = (try? Self.projectKey(projectId)) ?? projectId
                var remembered = RememberedRunStart(caller: key.caller, requestID: key.requestID, age: 0, projectId: projectKey, slot: slot)
                switch answer {
                case .started(let response):
                    remembered.runID = response.run.id
                    remembered.response = response
                case .restarted(let status):
                    remembered.runID = status.id
                    remembered.restarted = status
                }
                starts[key]?.task = nil
                starts[key]?.madeAt = now()
                starts[key]?.remembered = remembered
                saveStartsLogging()
            }
            return answer
        } catch {
            if starts[key]?.serial == mine {
                if starts[key]?.remembered?.failure != nil {
                    starts[key]?.task = nil
                } else {
                    let written = starts[key]?.remembered != nil
                    starts[key] = nil
                    if written { saveStartsLogging() }
                }
            }
            throw error
        }
    }

    /// Before the start (or restart) creates a terminal: writes that it may have, or throws and
    /// creates nothing.
    func markPending(_ key: StartKey, projectId: String, runID: String, slot: String? = nil) throws {
        guard let entry = starts[key], entry.task != nil else { return }
        starts[key]?.madeAt = now()
        starts[key]?.remembered = RememberedRunStart(caller: key.caller, requestID: key.requestID, age: 0, projectId: projectId,
                                                     runID: runID, slot: slot)
        do {
            try saveStarts()
        } catch {
            starts[key]?.remembered = nil
            starts[key]?.madeAt = nil
            Self.logger.error("runs: can't save the remembered starts: \(String(describing: error), privacy: .public)")
            throw RunStoreError.failed("the \(key.restart ? "restart" : "start") couldn't be remembered; nothing was started")
        }
    }

    /// The start created terminals and couldn't store its run: a repeat gets the same failure.
    func rememberFailure(_ key: StartKey, _ error: any Error) {
        guard starts[key]?.remembered != nil else { return }
        let message: String = if case RunStoreError.failed(let why) = error { why } else { "\(error)" }
        starts[key]?.madeAt = now()
        starts[key]?.remembered?.failure = message
        saveStartsLogging()
    }

    private func answer(_ remembered: RememberedRunStart?, for caller: RunCaller) async throws -> RunOnceAnswer {
        guard let remembered else { throw RunStoreError.failed("the remembered start has no answer") }
        if let response = remembered.response { return .started(response) }
        if let restarted = remembered.restarted { return .restarted(restarted) }
        if let failure = remembered.failure { throw RunStoreError.failed(failure) }
        if remembered.slot != nil {
            throw RunStoreError.conflict("the first restart with this requestID was cut off by a server restart after it may have started a terminal; nothing was started now",
                                         reason: RunRefusal.Reason.interrupted)
        }
        if let runID = remembered.runID, let run = runs.values.first(where: { $0.id == runID }) {
            let view = await view(run, live: await liveTerminals())
            return .started(RunStartResponse(started: true, run: Self.status(runs[run.projectId] ?? run, view, caller)))
        }
        throw RunStoreError.conflict("the first start with this requestID was cut off by a restart after it may have started terminals; nothing was started now",
                                     reason: RunRefusal.Reason.interrupted)
    }

    // MARK: - Hand-off and the file

    /// The remembered starts, oldest first, for a hand-off: answered ones and `pending` ones.
    public func exportStarts() -> [RememberedRunStart] {
        forgetExpiredStarts()
        return Self.exported(starts, now: now()).filter { $0.slot == nil }
    }

    /// The remembered slot restarts (issue 0251), as `exportStarts`; `restoreStarts` takes both.
    public func exportRestarts() -> [RememberedRunStart] {
        forgetExpiredStarts()
        return Self.exported(starts, now: now()).filter { $0.slot != nil }
    }

    /// Remembers starts a previous image exported, each for what is left of its window (`age +
    /// elapsed`, negative `elapsed` counting as 0), over one read from the file unless that one
    /// answered and this one didn't. Restarts (`slot` set) are keyed apart from starts. A start under
    /// way here, an expired one and one with more than one answer are skipped; past the limit the oldest go first. Returns how many it
    /// remembered.
    @discardableResult
    public func restoreStarts(_ remembered: [RememberedRunStart], elapsed: TimeInterval = 0) -> Int {
        forgetExpiredStarts()
        let current = now()
        var restored = 0
        for item in remembered.sorted(by: { $0.age > $1.age }) {
            let age = max(0, item.age) + max(0, elapsed)
            guard age < CreateRequestID.window, item.isWellFormed else { continue }
            let key = item.key
            if let known = starts[key], known.task != nil || (item.isPending && known.remembered?.isPending == false) { continue }
            if starts[key] == nil { makeRoomForStart() }
            startSerial += 1
            var kept = item
            kept.age = 0
            starts[key] = StartEntry(serial: startSerial, madeAt: current.addingTimeInterval(-age), remembered: kept)
            restored += 1
        }
        if restored > 0 { saveStartsLogging() }
        return restored
    }

    func setOnStartRepeat(_ hook: (@Sendable () -> Void)?) { onStartRepeat = hook }
    func setFailsSaves(_ fails: Bool) { failsSaves = fails }

    static func loadStarts(_ url: URL, now: Date) -> [StartKey: StartEntry] {
        let data: Data?
        do {
            data = try PrivateFile.read(url)
        } catch {
            logger.error("runs: can't read the remembered starts: \(String(describing: error), privacy: .public)")
            return [:]
        }
        guard let data else { return [:] }
        guard !JSONNesting.exceeds(data, depth: fileDepth), let file = try? BelfryJSON.decoder().decode(StoredRunStarts.self, from: data),
              file.version <= startsFormatVersion else {
            logger.error("runs: the remembered starts are unreadable; starting with none")
            return [:]
        }
        let elapsed = max(0, now.timeIntervalSince(file.savedAt))
        var loaded: [StartKey: StartEntry] = [:]
        var serial: UInt64 = 0
        let restarts = (file.restarts ?? []).filter { $0.slot != nil }
        let all = file.starts.filter { $0.slot == nil } + restarts
        for item in all.sorted(by: { $0.age > $1.age }).suffix(CreateRequestID.maxRemembered) {
            let age = max(0, item.age) + elapsed
            guard age < CreateRequestID.window, item.isWellFormed else { continue }
            serial += 1
            var kept = item
            kept.age = 0
            loaded[item.key] = StartEntry(serial: serial, madeAt: now.addingTimeInterval(-age), remembered: kept)
        }
        if !loaded.isEmpty { logger.notice("runs: remembered starts loaded \(loaded.count, privacy: .public)") }
        if loaded.count != file.starts.count + (file.restarts?.count ?? 0) || (file.starts + (file.restarts ?? [])).contains(where: { $0 != stored($0) }) {
            do {
                try writeStarts(loaded, now: now, to: url)
            } catch {
                logger.error("runs: can't save the remembered starts: \(String(describing: error), privacy: .public)")
            }
        }
        return loaded
    }

    /// The starts as the file keeps them (`stored`).
    static func writeStarts(_ starts: [StartKey: StartEntry], now: Date, to url: URL) throws {
        let kept = exported(starts, now: now).map(stored)
        let restarts = kept.filter { $0.slot != nil }
        let file = StoredRunStarts(version: startsFormatVersion, savedAt: now, starts: kept.filter { $0.slot == nil },
                                   restarts: restarts.isEmpty ? nil : restarts)
        try PrivateFile.write(try BelfryJSON.encoder().encode(file), to: url)
    }

    /// A remembered start as the file keeps it: never a terminal's secrets, so each result's
    /// `terminal` is left out (its slot, status and error stay; the run's slots name the
    /// terminals), and never the arrangement or a slot's `command`.
    static func stored(_ item: RememberedRunStart) -> RememberedRunStart {
        var item = item
        if var response = item.response {
            response.results = response.results.map { RunSlotResult(slot: $0.slot, status: $0.status, error: $0.error) }
            response.run = storedStatus(response.run)
            item.response = response
        }
        item.restarted = item.restarted.map(storedStatus)
        return item
    }

    private static func storedStatus(_ status: RunStatus) -> RunStatus {
        var status = status
        status.arrangement = nil
        for index in status.slots.indices { status.slots[index].command = nil }
        return status
    }

    private static func exported(_ starts: [StartKey: StartEntry], now: Date) -> [RememberedRunStart] {
        starts.values.compactMap { entry -> (RememberedRunStart, Date, UInt64)? in
            guard let madeAt = entry.madeAt, var remembered = entry.remembered else { return nil }
            remembered.age = max(0, now.timeIntervalSince(madeAt))
            return (remembered, madeAt, entry.serial)
        }
        .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
        .map(\.0)
    }

    private func saveStarts() throws {
        guard let startsURL else { return }
        forgetExpiredStarts()
        try Self.writeStarts(starts, now: now(), to: startsURL)
    }

    private func saveStartsLogging() {
        do {
            try saveStarts()
        } catch {
            Self.logger.error("runs: can't save the remembered starts: \(String(describing: error), privacy: .public)")
        }
    }

    @discardableResult
    private func forgetExpiredStarts() -> Bool {
        let cutoff = now().addingTimeInterval(-CreateRequestID.window)
        let count = starts.count
        starts = starts.filter { _, entry in entry.task != nil || (entry.madeAt.map { $0 > cutoff } ?? false) }
        return starts.count != count
    }

    /// Forgets expired starts and, when any was, writes the file without them.
    func pruneExpiredStarts() {
        if forgetExpiredStarts() { saveStartsLogging() }
    }

    /// Forgets the oldest remembered starts until there is room for one more; those under way stay.
    private func makeRoomForStart() {
        while starts.count >= CreateRequestID.maxRemembered {
            let made = starts.compactMap { key, entry in
                entry.task == nil ? entry.madeAt.map { (key: key, at: $0, serial: entry.serial) } : nil
            }
            guard let oldest = made.min(by: { ($0.at, $0.serial) < ($1.at, $1.serial) }) else { return }
            starts[oldest.key] = nil
        }
    }

    /// `joined(_:by:)` for a single create inside `CreateOnce` (issue 0239): when the run can't be
    /// stored the terminal still runs, so the create answers the failure and a repeat gets the
    /// terminal.
    public static func join(_ created: CreatedTerminal, by client: ClientIdentity, in runs: RunStore?) async throws {
        guard let runs else { return }
        do {
            try await runs.joined(created, by: client)
        } catch RunStoreError.failed(let why) {
            throw CreateOnce.AnsweredThenFailed(answer: created, error: RunStoreError.failed(why))
        }
    }
}
