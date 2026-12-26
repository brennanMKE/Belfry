// RunStartOnce.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// A run start remembered by caller and `requestID` (issue 0239), as the starts file and a
/// hand-off keep it. Exactly one of `response` and `failure` is set once the start answered;
/// neither while it is `pending`: its terminals may have been created and typed into, and no answer
/// was recorded. In memory and in a hand-off it holds terminal secrets (never logged); the file
/// never does.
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

    public init(caller: String, requestID: String, age: TimeInterval, projectId: String, runID: String? = nil,
                response: RunStartResponse? = nil, failure: String? = nil) {
        self.caller = caller
        self.requestID = requestID
        self.age = age
        self.projectId = projectId
        self.runID = runID
        self.response = response
        self.failure = failure
    }

    public var isPending: Bool { response == nil && failure == nil }
}

/// `project-run-starts.json`: the remembered starts, each `age` as of `savedAt` (wall clock).
struct StoredRunStarts: Codable {
    var version: Int
    var savedAt: Date
    var starts: [RememberedRunStart]
}

struct StartKey: Hashable, Sendable {
    var caller: String
    var requestID: String
}

struct StartEntry {
    let serial: UInt64
    /// The start under way in this process; nil once it answered, and for one restored.
    var task: Task<RunStartResponse, any Error>?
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
/// atomically by rename) without the terminals' secrets, so a repeat answered from the file after
/// a restart has each result's `terminal` left out; a hand-off carries them whole. Loading drops
/// expired entries from the file at once. Order: a start writes a `pending` entry
/// naming its new run's id before it creates any terminal (it refuses with `500` and creates
/// nothing if it can't), stores the run, then writes its answer. So a server that stops at any
/// point after its terminals may have been typed into finds the entry when it starts again: a
/// repeat of a `pending` start whose run was stored answers that run (`started`, no `results`), one
/// whose run wasn't is refused `409 interrupted`. Neither starts or types anything.
///
/// Times are the store's wall clock (`now`); a restart measures its gap by the wall clock too,
/// from the file's `savedAt` (never negative), and a hand-off by the monotonic clock.
extension RunStore {
    public static let startsFileName = "project-run-starts.json"
    static let startsFormatVersion = 1

    public func start(_ projectId: String, _ request: RunStartRequest, for caller: RunCaller) async throws -> RunStartResponse {
        guard let requestID = request.requestID else { return try await startRun(projectId, request, for: caller, once: nil) }
        if let problem = CreateRequestID.problem(with: requestID) { throw RunStoreError.invalid(problem) }
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not start terminals") }
        forgetExpiredStarts()
        let key = StartKey(caller: CreateOnce.callerKey(caller.identity), requestID: requestID)
        if let entry = starts[key] {
            onStartRepeat?()
            Self.logger.notice("runs: a start was repeated; answering the first")
            if let task = entry.task { return try await task.value }
            return try await answer(entry.remembered, for: caller)
        }
        makeRoomForStart()
        startSerial += 1
        let mine = startSerial
        let task = Task { try await self.startRun(projectId, request, for: caller, once: key) }
        starts[key] = StartEntry(serial: mine, task: task)
        do {
            let response = try await task.value
            if starts[key]?.serial == mine {
                let projectKey = (try? Self.projectKey(projectId)) ?? projectId
                starts[key]?.task = nil
                starts[key]?.madeAt = now()
                starts[key]?.remembered = RememberedRunStart(caller: key.caller, requestID: key.requestID, age: 0,
                                                             projectId: projectKey, runID: response.run.id, response: response)
                saveStartsLogging()
            }
            return response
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

    /// Before the start creates a terminal: writes that it may have, or throws and creates nothing.
    func markPending(_ key: StartKey, projectId: String, runID: String) throws {
        guard let entry = starts[key], entry.task != nil else { return }
        starts[key]?.madeAt = now()
        starts[key]?.remembered = RememberedRunStart(caller: key.caller, requestID: key.requestID, age: 0, projectId: projectId,
                                                     runID: runID)
        do {
            try saveStarts()
        } catch {
            starts[key]?.remembered = nil
            starts[key]?.madeAt = nil
            Self.logger.error("runs: can't save the remembered starts: \(String(describing: error), privacy: .public)")
            throw RunStoreError.failed("the start couldn't be remembered; nothing was started")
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

    private func answer(_ remembered: RememberedRunStart?, for caller: RunCaller) async throws -> RunStartResponse {
        guard let remembered else { throw RunStoreError.failed("the remembered start has no answer") }
        if let response = remembered.response { return response }
        if let failure = remembered.failure { throw RunStoreError.failed(failure) }
        if let runID = remembered.runID, let run = runs.values.first(where: { $0.id == runID }) {
            let view = await view(run, live: await liveTerminals())
            return RunStartResponse(started: true, run: Self.status(runs[run.projectId] ?? run, view, caller))
        }
        throw RunStoreError.conflict("the first start with this requestID was cut off by a restart after it may have started terminals; nothing was started now",
                                     reason: RunRefusal.Reason.interrupted)
    }

    // MARK: - Hand-off and the file

    /// The remembered starts, oldest first, for a hand-off: answered ones and `pending` ones.
    public func exportStarts() -> [RememberedRunStart] {
        forgetExpiredStarts()
        return Self.exported(starts, now: now())
    }

    /// Remembers starts a previous image exported, each for what is left of its window (`age +
    /// elapsed`, negative `elapsed` counting as 0), over one read from the file unless that one
    /// answered and this one didn't. A start under way here, an expired one and one with both a
    /// response and a failure are skipped; past the limit the oldest go first. Returns how many it
    /// remembered.
    @discardableResult
    public func restoreStarts(_ remembered: [RememberedRunStart], elapsed: TimeInterval = 0) -> Int {
        forgetExpiredStarts()
        let current = now()
        var restored = 0
        for item in remembered.sorted(by: { $0.age > $1.age }) {
            let age = max(0, item.age) + max(0, elapsed)
            guard age < CreateRequestID.window, item.response == nil || item.failure == nil else { continue }
            let key = StartKey(caller: item.caller, requestID: item.requestID)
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
        for item in file.starts.sorted(by: { $0.age > $1.age }).suffix(CreateRequestID.maxRemembered) {
            let age = max(0, item.age) + elapsed
            guard age < CreateRequestID.window, item.response == nil || item.failure == nil else { continue }
            serial += 1
            var kept = item
            kept.age = 0
            loaded[StartKey(caller: item.caller, requestID: item.requestID)] = StartEntry(serial: serial, madeAt: now.addingTimeInterval(-age),
                                                                                       remembered: kept)
        }
        if !loaded.isEmpty { logger.notice("runs: remembered starts loaded \(loaded.count, privacy: .public)") }
        if loaded.count != file.starts.count || file.starts.contains(where: { $0.response?.results.contains { $0.terminal != nil } == true }) {
            do {
                try writeStarts(loaded, now: now, to: url)
            } catch {
                logger.error("runs: can't save the remembered starts: \(String(describing: error), privacy: .public)")
            }
        }
        return loaded
    }

    /// The starts as the file keeps them: never a terminal's secrets, so each result's `terminal`
    /// is left out (its slot, status and error stay; the run's slots name the terminals).
    static func writeStarts(_ starts: [StartKey: StartEntry], now: Date, to url: URL) throws {
        let kept = exported(starts, now: now).map { item -> RememberedRunStart in
            var item = item
            if var response = item.response {
                response.results = response.results.map { RunSlotResult(slot: $0.slot, status: $0.status, error: $0.error) }
                item.response = response
            }
            return item
        }
        let file = StoredRunStarts(version: startsFormatVersion, savedAt: now, starts: kept)
        try PrivateFile.write(try BelfryJSON.encoder().encode(file), to: url)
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

    private func forgetExpiredStarts() {
        let cutoff = now().addingTimeInterval(-CreateRequestID.window)
        starts = starts.filter { _, entry in entry.task != nil || (entry.madeAt.map { $0 > cutoff } ?? false) }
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
