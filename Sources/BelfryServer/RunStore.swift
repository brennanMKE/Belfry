// RunStore.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// Who asks the run store: a paired device with its permissions, or a local client, which may do
/// anything but control another creator's `creatorOnly` process.
public enum RunCaller: Sendable {
    case device(Caller)
    case local(ClientIdentity)

    public var identity: ClientIdentity {
        switch self {
        case .device(let caller): caller.identity
        case .local(let client): client
        }
    }

    var writer: DocumentWriter {
        switch self {
        case .device(let caller): .device(name: caller.device.name, keyHash: caller.device.pin.hex)
        case .local(let client): .local(client.localClient ?? client.deviceName)
        }
    }

    /// Start, end, restart and the arrangement need `controlOwn`; local clients always may.
    var controlsOwn: Bool {
        switch self {
        case .device(let caller): caller.permissions.contains(.controlOwn)
        case .local: true
        }
    }

    func canSee(_ creator: TerminalCreator?) -> Bool {
        switch self {
        case .device(let caller): caller.canSee(creator: creator)
        case .local: true
        }
    }

    func controlProblem(_ terminal: TerminalInfo) -> PTYProviderError? {
        switch self {
        case .device(let caller):
            do throws(PTYProviderError) {
                try caller.check(.control, on: terminal)
                return nil
            } catch {
                return error
            }
        case .local(let client):
            guard terminal.controllerPolicy.restrictsControlToCreator, !client.isCreator(of: terminal) else { return nil }
            return .notPermitted("only the creator of this process may control it")
        }
    }

    func endProblem(_ terminal: TerminalInfo) -> PTYProviderError? {
        switch self {
        case .device(let caller):
            do throws(PTYProviderError) {
                try caller.check(.terminate, on: terminal)
                return nil
            } catch {
                return error
            }
        case .local: return nil
        }
    }
}

/// Why the run store refused a request (issue 0186), answered as a `RunRefusal`.
public enum RunStoreError: Error, Sendable, Equatable {
    case invalid(String)
    case notFound(String)
    case notPermitted(String, terminals: [String]? = nil)
    case conflict(String, reason: String, revision: UInt64? = nil, terminals: [String]? = nil)
    case limit(String)
    case failed(String)
    /// Every terminal of a start failed: the first one's answer.
    case created(status: Int, body: ErrorBody)

    public var refusal: (status: Int, body: RunRefusal) {
        switch self {
        case .invalid(let why): (400, RunRefusal(error: why, code: BelfryErrorCode.invalidRequest))
        case .notFound(let what): (404, RunRefusal(error: what, code: BelfryErrorCode.notFound))
        case .notPermitted(let why, let terminals):
            (409, RunRefusal(error: "not permitted: \(why)", code: BelfryErrorCode.notPermitted, terminals: terminals))
        case .conflict(let why, let reason, let revision, let terminals):
            (409, RunRefusal(error: why, code: BelfryErrorCode.conflict, reason: reason, revision: revision, terminals: terminals))
        case .limit(let why): (429, RunRefusal(error: why, code: BelfryErrorCode.limitReached))
        case .failed(let why): (500, RunRefusal(error: why, code: BelfryErrorCode.internal))
        case .created(let status, let body):
            (status, RunRefusal(error: body.error, code: body.code ?? BelfryErrorCode.internal, reason: body.reason))
        }
    }
}

/// Running Projects (issue 0186): at most one run per Project id, shared by the device API and the
/// local tier so their requests are ordered per Project. Runs live in one JSON file in the data
/// folder (0600 in a 0700 folder, replaced atomically, nesting checked before decoding), read at
/// start, so restarts and hand-offs keep them; a member's state is read live from the provider and
/// its records, and an exit the store has seen is kept in the run, so after a real restart a run
/// reads `lost` only for members that vanished with no exit recorded, keeping its slots, snapshot
/// and arrangement.
///
/// Project ids are UUIDs in any case, kept in lowercase (issue 0196). Every change re-reads the run
/// after its last suspension and saves it with no suspension in between, so a write made meanwhile
/// (a join, an arrangement, a recorded exit) is never undone.
///
/// Never logs commands, arrangements, names or folders: a log line names the Project and run ids,
/// counts and the outcome.
public actor RunStore {
    public static let fileName = "project-runs.json"
    static let formatVersion = 1
    static let fileDepth = 16

    public nonisolated let url: URL?
    /// The remembered starts (issue 0239), beside `url`.
    public nonisolated let startsURL: URL?
    let provider: any PTYProvider
    let limiter: TerminalLimiter
    let documents: DocumentStore?
    let now: @Sendable () -> Date
    var runs: [String: StoredRun] = [:]
    private var busy: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Terminals the provider has listed since this store started: one of them that is no longer
    /// listed and has no record ended and was dropped; it wasn't lost with a restart.
    private var seen: Set<String> = []
    /// Projects whose end is under way in this store; a stored `ending` outside it is a leftover.
    private var ending: Set<String> = []
    /// Terminals an end has asked to end that were still running when last listed (issue 0253).
    private var endedByRuns: Set<String> = []
    private var settling: Task<Void, Never>?
    /// Starts remembered by caller and `requestID` (issue 0239), in `startsURL`.
    var starts: [StartKey: StartEntry] = [:]
    var startSerial: UInt64 = 0
    /// Runs when a repeated start finds its first; tests use it to know a repeat is waiting.
    var onStartRepeat: (@Sendable () -> Void)?
    /// Makes every save of the runs fail, for tests.
    var failsSaves = false

    /// Loads `url` (nil keeps runs in memory). A file that can't be read, nests too deep or is a
    /// newer format is moved aside (`project-runs.unreadable-<time>.json`) and logged, and the
    /// store starts empty; it throws only when it can't move it.
    public init(url: URL?, provider: any PTYProvider, limiter: TerminalLimiter, documents: DocumentStore? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.url = url
        self.provider = provider
        self.limiter = limiter
        self.documents = documents
        self.now = { Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)) }
        startsURL = url.map { $0.deletingLastPathComponent().appending(path: Self.startsFileName) }
        if let startsURL { starts = Self.loadStarts(startsURL, now: self.now()) }
        guard let url else { return }
        let data: Data?
        do {
            data = try PrivateFile.read(url)
        } catch {
            data = Data("unreadable".utf8)
        }
        guard let data else { return }
        if !JSONNesting.exceeds(data, depth: Self.fileDepth),
           let file = try? BelfryJSON.decoder().decode(StoredRuns.self, from: data), file.version <= Self.formatVersion {
            var loaded: [String: StoredRun] = [:]
            for var run in file.runs {
                run.projectId = ProjectRuns.normalizedID(run.projectId) ?? run.projectId
                if let kept = loaded[run.projectId], kept.startedAt > run.startedAt { continue }
                loaded[run.projectId] = run
            }
            runs = loaded
            Self.logger.notice("runs: loaded \(file.runs.count, privacy: .public)")
            return
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let aside = "project-runs.unreadable-\(stamp).json"
        try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appending(path: aside))
        Self.logger.error("runs: unreadable; moved aside to \(aside, privacy: .public), starting with none")
    }

    static var logger: Logger { BelfryLogging.logger("Runs") }

    // MARK: - Reads

    /// Every run the caller may see: devices with `controlOwn` see every run (the definition is
    /// shared), others those with a member they may see.
    public func list(for caller: RunCaller) async -> RunList {
        await settle()
        let live = await liveTerminals()
        var summaries: [RunSummary] = []
        for run in runs.values.sorted(by: { $0.projectId < $1.projectId }) {
            let view = await view(run, live: live)
            guard Self.canSee(view, caller) else { continue }
            var counts = RunMemberCounts(total: view.slots.count)
            for slot in view.slots {
                switch slot.live.state {
                case .running: counts.running += 1
                case .exited: counts.exited += 1
                case .lost: counts.lost += 1
                default: counts.empty += 1
                }
            }
            let status = Self.status(run, view, caller)
            summaries.append(RunSummary(id: run.id, projectId: run.projectId, name: run.snapshot.name, color: run.snapshot.color,
                                        icon: run.snapshot.icon, state: view.state, members: counts,
                                        membersRevision: run.membersRevision, arrangementRevision: run.arrangementRevision,
                                        connected: status.connected, lastConnectedAt: status.lastConnectedAt))
        }
        return RunList(runs: summaries)
    }

    public func status(_ projectId: String, for caller: RunCaller) async throws(RunStoreError) -> RunStatus {
        let projectId = try Self.projectKey(projectId)
        await settle()
        guard let run = runs[projectId] else { throw .notFound("no run of Project \(projectId)") }
        let view = await view(run, live: await liveTerminals())
        guard Self.canSee(view, caller) else { throw .notFound("no run of Project \(projectId)") }
        return Self.status(run, view, caller)
    }

    // MARK: - Start

    /// The start itself; `once` names the remembered start it answers (issue 0239, see `start`).
    func startRun(_ projectId: String, _ request: RunStartRequest, for caller: RunCaller, once: StartKey?) async throws
        -> RunStartResponse {
        let projectId = try Self.projectKey(projectId)
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not start terminals") }
        let fromArrangement = request.from != nil
        if let from = request.from, from != ProjectRuns.fromArrangement {
            throw RunStoreError.invalid("from is \"\(ProjectRuns.fromArrangement)\" or absent")
        }
        let adopting = request.adopt == true || request.adoptOnly == true
        if fromArrangement, adopting { throw RunStoreError.invalid("adopt and from can't be combined") }
        if let definition = request.definition, (definition.revision == nil) == (definition.inline == nil) {
            throw RunStoreError.invalid("a definition names exactly one of revision and inline")
        }
        if request.definition == nil, !fromArrangement { throw RunStoreError.invalid("a start names a definition") }
        if let hash = request.commandsHash, hash.utf8.count != 64 { throw RunStoreError.invalid("commandsHash is 64 hex digits") }
        let extras = RunExtras(labels: request.labels ?? [:], slotLabels: request.slotLabels ?? [:], tags: request.tags ?? [])
        try Self.check(extras)
        if let arrangement = request.arrangement { try Self.check(arrangement: arrangement) }

        await settle()
        await acquire(projectId)
        defer { release(projectId) }
        let endingBefore = await provider.endingTerminals()
        let live = await liveTerminals()
        let existing = runs[projectId]
        if let existing {
            let view = await view(existing, live: live)
            if view.state.isLive {
                Self.logger.notice("runs: start \(projectId, privacy: .public): already running as \(existing.id, privacy: .public)")
                return RunStartResponse(started: false, run: Self.status(runs[projectId] ?? existing, view, caller))
            }
            if fromArrangement, view.state != .lost {
                throw RunStoreError.conflict("the run isn't lost; start it from its definition", reason: RunRefusal.Reason.notLost)
            }
        } else if fromArrangement {
            throw RunStoreError.conflict("there is no lost run to rebuild", reason: RunRefusal.Reason.notLost)
        }
        let running = await runningNow(endingBefore: endingBefore)
        let labelled = live.values.filter { terminal in
            terminal.state == .running && running.contains(terminal.id)
                && (ProjectRuns.isLabelled(terminal.labels, for: projectId)
                    || (existing.map { terminal.labels[ProjectRuns.runLabel] == $0.id } ?? false))
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        if request.adoptOnly == true, labelled.isEmpty {
            Self.logger.notice("runs: start \(projectId, privacy: .public): adopt only, and none of its terminals runs")
            throw RunStoreError.conflict("none of the Project's terminals runs; nothing to adopt, nothing started",
                                         reason: RunRefusal.Reason.nothingToAdopt)
        }
        let resolved = try await resolve(request.definition, projectId)
        if !labelled.isEmpty {
            guard adopting, let resolved else {
                throw RunStoreError.conflict("the Project's terminals are running without a run; adopt them or end them",
                                             reason: RunRefusal.Reason.running, terminals: labelled.map(\.id))
            }
            return try await adopt(labelled, projectId, resolved, existing: existing, request: request, live: live, for: caller)
        }

        let snapshot = resolved.map { StoredSnapshot($0.project, revision: $0.revision) } ?? existing!.snapshot
        let runID = UUID().uuidString.lowercased()
        var plan: [PlannedSlot] = []
        if fromArrangement, let existing {
            let records = await provider.terminalRecords(existing.slots.compactMap(\.terminal))
            for slot in existing.slots {
                let tab = snapshot.tabs.first { $0.id == slot.slot }
                let named = slot.terminal.flatMap { records[$0]?.description } ?? slot.title ?? tab?.title
                plan.append(PlannedSlot(slot: slot.slot, folder: tab.map { snapshot.folder(of: $0) } ?? slot.folder ?? snapshot.folder,
                                        title: named, command: tab?.command))
            }
        } else {
            plan = snapshot.tabs.map { PlannedSlot(slot: $0.id, folder: snapshot.folder(of: $0), title: $0.title, command: $0.command) }
        }
        guard !plan.isEmpty else {
            throw RunStoreError.invalid(fromArrangement ? "the run keeps no slots to start" : "the Project has no Tabs to start")
        }
        try Self.check(extras, for: plan.map(\.slot))
        let typing = request.commands != false
        try Self.approve(plan.compactMap { item in item.command.map { (item.slot, $0) } }, typing: typing, hash: request.commandsHash)
        let dropping = try await makeRoom(for: projectId, live: live)
        if let once { try markPending(once, projectId: projectId, runID: runID) }

        let (slots, results) = try await create(plan, runID: runID, projectId: projectId, typing: typing, extras: extras,
                                                request: request, for: caller)
        guard slots.contains(where: { $0.terminal != nil }) else {
            let first = results.first
            throw RunStoreError.created(status: first?.status ?? 500,
                                        body: first?.error ?? ErrorBody(error: "no terminal could be started", code: BelfryErrorCode.internal))
        }
        var run = StoredRun(id: runID, projectId: projectId, snapshot: snapshot, slots: slots, membersRevision: 1,
                            startedAt: now(), startedBy: caller.writer)
        run.extras = extras.isEmpty ? nil : extras
        if fromArrangement, let existing, let kept = runs[projectId], kept.id == existing.id {
            run.arrangement = kept.arrangement
            run.arrangementRevision = kept.arrangementRevision
            run.arrangementWriteId = kept.arrangementWriteId
        }
        Self.arrange(&run, request.arrangement)
        do {
            try commit(run, dropping: dropping)
        } catch {
            if let once { rememberFailure(once, error) }
            throw error
        }
        Self.logger.notice("runs: started \(projectId, privacy: .public) as \(runID, privacy: .public): \(slots.count(where: { $0.terminal != nil }), privacy: .public) of \(slots.count, privacy: .public) terminals\(fromArrangement ? " from the arrangement" : "", privacy: .public)\(typing ? "" : ", no commands", privacy: .public)")
        let view = await view(run, live: await liveTerminals())
        return RunStartResponse(started: true, run: Self.status(runs[projectId] ?? run, view, caller), results: results)
    }

    private func adopt(_ terminals: [TerminalInfo], _ projectId: String, _ resolved: Resolved, existing: StoredRun?,
                       request: RunStartRequest, live: [String: TerminalInfo], for caller: RunCaller) async throws -> RunStartResponse {
        let refused = terminals.filter { caller.controlProblem($0) != nil }
        guard refused.isEmpty else {
            throw RunStoreError.notPermitted("this device may not control every terminal it would adopt", terminals: refused.map(\.id))
        }
        let dropping = try await makeRoom(for: projectId, live: live)
        let snapshot = StoredSnapshot(resolved.project, revision: resolved.revision)
        let runID = UUID().uuidString.lowercased()
        var taken: [String: StoredSlot] = [:]
        var extra: [StoredSlot] = []
        for terminal in terminals {
            if let slot = ProjectRuns.slot(in: terminal.labels), Self.isValidSlot(slot), taken[slot] == nil {
                taken[slot] = StoredSlot(slot: slot, terminal: terminal.id, folder: terminal.workingDirectory)
            } else {
                extra.append(StoredSlot(slot: UUID().uuidString, terminal: terminal.id, folder: terminal.workingDirectory))
            }
        }
        var slots = snapshot.tabs.map { tab in taken.removeValue(forKey: tab.id) ?? StoredSlot(slot: tab.id, title: tab.title) }
        let order = Dictionary(terminals.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        slots += (Array(taken.values) + extra).sorted { (order[$0.terminal ?? ""] ?? 0) < (order[$1.terminal ?? ""] ?? 0) }
        var run = StoredRun(id: runID, projectId: projectId, snapshot: snapshot, slots: slots, membersRevision: 1,
                            startedAt: now(), startedBy: caller.writer)
        if let existing, let kept = runs[projectId], kept.id == existing.id {
            run.arrangement = kept.arrangement
            run.arrangementRevision = kept.arrangementRevision
            run.arrangementWriteId = kept.arrangementWriteId
        }
        Self.arrange(&run, request.arrangement)
        try commit(run, dropping: dropping)
        for slot in slots {
            guard let id = slot.terminal, let terminal = terminals.first(where: { $0.id == id }) else { continue }
            await label(terminal, runID: runID, projectId: projectId, slot: slot.slot)
        }
        Self.logger.notice("runs: adopted \(terminals.count, privacy: .public) terminals into \(projectId, privacy: .public) as \(runID, privacy: .public)")
        let view = await view(runs[projectId] ?? run, live: await liveTerminals())
        return RunStartResponse(started: true, adopted: true, run: Self.status(runs[projectId] ?? run, view, caller))
    }

    /// The terminals running and not being ended (issue 0253), listed again after `live`: those an
    /// end of this store asked to end, and those the provider says are ending before `live` was
    /// listed, before this listing or after it, are left out, as are those exited by now. So one
    /// that began ending or exited while `live` was read is never taken as running.
    private func runningNow(endingBefore: Set<String>) async -> Set<String> {
        var dying = endingBefore.union(await provider.endingTerminals())
        let listed = await provider.terminals()
        dying.formUnion(await provider.endingTerminals())
        dying.formUnion(endedByRuns)
        return Set(listed.filter { $0.state == .running }.map(\.id)).subtracting(dying)
    }

    // MARK: - Members

    /// Adds running terminals labelled for the Project that the caller may control. One being
    /// ended (issue 0253) is refused as one that isn't running.
    public func addMembers(_ projectId: String, _ request: RunMembersRequest, for caller: RunCaller) async throws -> RunStatus {
        let projectId = try Self.projectKey(projectId)
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not change runs") }
        guard (1...ProjectRuns.maxMembersPerRequest).contains(request.terminals.count) else {
            throw RunStoreError.invalid("name 1 to \(ProjectRuns.maxMembersPerRequest) terminals")
        }
        await settle()
        await acquire(projectId)
        defer { release(projectId) }
        guard let first = runs[projectId] else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        let endingBefore = await provider.endingTerminals()
        let live = await liveTerminals()
        let running = await runningNow(endingBefore: endingBefore)
        guard var run = runs[projectId], run.id == first.id else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        try requireRunning(run, live: live)
        var hidden: [String] = [], unlabelled: [String] = [], refused: [String] = []
        var adding: [TerminalInfo] = []
        for id in Set(request.terminals).sorted() where !run.slots.contains(where: { $0.terminal == id }) {
            guard let terminal = live[id], caller.canSee(terminal.creator) else { hidden.append(id); continue }
            guard terminal.state == .running, running.contains(id),
                  ProjectRuns.isLabelled(terminal.labels, for: projectId) || terminal.labels[ProjectRuns.runLabel] == run.id else {
                unlabelled.append(id)
                continue
            }
            if caller.controlProblem(terminal) != nil { refused.append(id) } else { adding.append(terminal) }
        }
        if !hidden.isEmpty { throw RunStoreError.notFound("no terminal \(hidden.joined(separator: ", "))") }
        if !unlabelled.isEmpty {
            throw RunStoreError.conflict("only running terminals labelled for this Project may join",
                                         reason: RunRefusal.Reason.notRunning, terminals: unlabelled)
        }
        if !refused.isEmpty { throw RunStoreError.notPermitted("this device may not control every terminal named", terminals: refused) }
        guard !adding.isEmpty else { return Self.status(run, await view(run, live: live), caller) }
        var labelling: [(TerminalInfo, String)] = []
        for terminal in adding.sorted(by: { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }) {
            labelling.append((terminal, Self.place(terminal, in: &run)))
        }
        run.membersRevision += 1
        try commit(run)
        Self.logger.notice("runs: \(adding.count, privacy: .public) joined \(projectId, privacy: .public)")
        for (terminal, slot) in labelling { await label(terminal, runID: run.id, projectId: projectId, slot: slot) }
        let latest = runs[projectId] ?? run
        return Self.status(latest, await view(latest, live: await liveTerminals()), caller)
    }

    /// Before a create that carries `belfry.run`: refuses one naming a run that isn't running
    /// (unknown, ending, ended by an end or by itself, or lost).
    public func admit(_ request: CreateTerminalRequest) async throws(RunStoreError) {
        guard let runID = request.labels[ProjectRuns.runLabel] else { return }
        await settle()
        guard await running(runID.lowercased()) != nil else {
            throw .conflict("run \(runID) isn't running", reason: RunRefusal.Reason.notRunning)
        }
    }

    /// The run with id `runID` when it is `running`, read again after the provider was.
    private func running(_ runID: String) async -> StoredRun? {
        guard let run = runs.values.first(where: { $0.id == runID }), run.phase == .active else { return nil }
        guard await view(run, live: await liveTerminals()).state == .running,
              let current = runs[run.projectId], current.id == run.id, current.phase == .active else { return nil }
        return current
    }

    /// After a create that carried `belfry.run`: the terminal joins that run, in its `belfry.slot`
    /// when free, else a new slot. A run that stopped taking members meanwhile gets it ended, and
    /// the create is refused.
    public func joined(_ created: CreatedTerminal, by client: ClientIdentity) async throws {
        guard let runID = created.terminal.labels[ProjectRuns.runLabel]?.lowercased() else { return }
        await settle()
        seen.insert(created.terminal.id)
        guard var run = await running(runID) else {
            try? await provider.terminate(created.terminal.id, by: client)
            throw RunStoreError.conflict("the run ended before the terminal could join", reason: RunRefusal.Reason.notRunning)
        }
        let terminal = created.terminal
        let slot = Self.place(terminal, in: &run)
        run.membersRevision += 1
        try commit(run)
        Self.logger.notice("runs: a new terminal joined \(run.projectId, privacy: .public)")
        if terminal.labels[ProjectRuns.slotLabel] != slot || terminal.labels[ProjectRuns.projectLabel] != run.projectId
            || terminal.labels[ProjectRuns.runLabel] != run.id {
            await label(terminal, runID: run.id, projectId: run.projectId, slot: slot)
        }
    }

    /// Puts `terminal` in its `belfry.slot` (or `batty.slot`) when that is free, else a new slot.
    private static func place(_ terminal: TerminalInfo, in run: inout StoredRun) -> String {
        let wanted = ProjectRuns.slot(in: terminal.labels)
        let slot = wanted.flatMap { candidate in
            isValidSlot(candidate) && !run.slots.contains(where: { $0.slot == candidate && $0.terminal != nil }) ? candidate : nil
        } ?? UUID().uuidString
        if let index = run.slots.firstIndex(where: { $0.slot == slot }) {
            run.slots[index].terminal = terminal.id
            run.slots[index].folder = terminal.workingDirectory
            run.slots[index].exited = nil
            run.slots[index].exitCode = nil
        } else {
            run.slots.append(StoredSlot(slot: slot, terminal: terminal.id, folder: terminal.workingDirectory))
        }
        return slot
    }

    // MARK: - Slots

    /// Starts an exited, lost or empty slot again, under the approval rule for its command alone.
    /// `once` names the remembered restart it answers (issue 0251, see `restart`).
    func restartSlot(_ projectId: String, slot: String, _ request: RunRestartRequest, for caller: RunCaller, once: StartKey?) async throws
        -> RunStatus {
        let projectId = try Self.projectKey(projectId)
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not start terminals") }
        await settle()
        await acquire(projectId)
        defer { release(projectId) }
        guard let run = runs[projectId] else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        let live = await liveTerminals()
        try requireRunning(run, live: live)
        guard let index = run.slots.firstIndex(where: { $0.slot == slot }) else { throw RunStoreError.notFound("no slot \(slot)") }
        if let replaces = request.replaces, (run.slots[index].terminal ?? "").lowercased() != replaces.lowercased() {
            throw RunStoreError.conflict("the slot's terminal isn't the one named; nothing was started", reason: RunRefusal.Reason.slotMoved)
        }
        let view = await view(run, live: live)
        guard view.slots[index].live.state != .running else {
            throw RunStoreError.conflict("the slot's terminal is running", reason: RunRefusal.Reason.slotRunning)
        }
        let stored = run.slots[index]
        let tab = run.snapshot.tabs.first { $0.id == slot }
        let records = await provider.terminalRecords(stored.terminal.map { [$0] } ?? [])
        let title = stored.terminal.flatMap { live[$0]?.description ?? records[$0]?.description } ?? stored.title ?? tab?.title
        let item = PlannedSlot(slot: slot, folder: Self.restartFolder(run, stored, tab: tab), title: title, command: tab?.command)
        let typing = request.commands != false
        try Self.approve(item.command.map { [(slot, $0)] } ?? [], typing: typing, hash: request.commandsHash)
        if let once { try markPending(once, projectId: projectId, runID: run.id, slot: slot) }
        let (slots, results) = try await create([item], runID: run.id, projectId: projectId, typing: typing,
                                                extras: run.extras ?? RunExtras(),
                                                request: RunStartRequest(client: request.client, columns: request.columns, rows: request.rows),
                                                for: caller)
        guard let made = slots.first, made.terminal != nil else {
            let first = results.first
            throw RunStoreError.created(status: first?.status ?? 500,
                                        body: first?.error ?? ErrorBody(error: "the terminal couldn't be started", code: BelfryErrorCode.internal))
        }
        guard var current = runs[projectId], current.id == run.id else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        if let at = current.slots.firstIndex(where: { $0.slot == slot }) { current.slots[at] = made } else { current.slots.append(made) }
        current.membersRevision += 1
        do {
            try commit(current)
        } catch {
            if let once { rememberFailure(once, error) }
            throw error
        }
        Self.logger.notice("runs: restarted a slot of \(projectId, privacy: .public)\(typing ? "" : ", no command", privacy: .public)")
        return Self.status(current, await self.view(current, live: await liveTerminals()), caller)
    }

    static func restartFolder(_ run: StoredRun, _ stored: StoredSlot, tab: StoredSnapshot.Tab?) -> String {
        tab.map { run.snapshot.folder(of: $0) } ?? stored.folder ?? run.snapshot.folder
    }

    /// Drops a slot whose terminal isn't running.
    public func removeSlot(_ projectId: String, slot: String, for caller: RunCaller) async throws -> RunStatus {
        let projectId = try Self.projectKey(projectId)
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not change runs") }
        await settle()
        await acquire(projectId)
        defer { release(projectId) }
        guard let first = runs[projectId] else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        guard let index = first.slots.firstIndex(where: { $0.slot == slot }) else { throw RunStoreError.notFound("no slot \(slot)") }
        let view = await view(first, live: await liveTerminals())
        guard view.slots[index].live.state != .running else {
            throw RunStoreError.conflict("the slot's terminal is running; end it first", reason: RunRefusal.Reason.slotRunning)
        }
        guard var run = runs[projectId], run.id == first.id else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        guard let at = run.slots.firstIndex(where: { $0.slot == slot }) else { throw RunStoreError.notFound("no slot \(slot)") }
        guard run.slots[at].terminal == first.slots[index].terminal else {
            throw RunStoreError.conflict("a terminal joined the slot; read the run again", reason: RunRefusal.Reason.slotRunning)
        }
        run.slots.remove(at: at)
        run.membersRevision += 1
        try commit(run)
        Self.logger.notice("runs: removed a slot of \(projectId, privacy: .public)")
        return Self.status(run, await self.view(run, live: await liveTerminals()), caller)
    }

    // MARK: - Arrangement

    /// Writes the arrangement when `ifRevision` is its revision; a retry with the last `writeId`
    /// answers the first result. A device needs to be able to control a running member.
    public func putArrangement(_ projectId: String, _ put: RunArrangementPut, for caller: RunCaller) async throws(RunStoreError)
        -> RunArrangementResult {
        let projectId = try Self.projectKey(projectId)
        guard DocumentsService.isValidID(put.writeId) else {
            throw .invalid("a writeId is 1 to \(DocumentsService.maxNameBytes) of A-Z a-z 0-9 - _")
        }
        try Self.check(arrangement: put.arrangement)
        guard caller.controlsOwn else { throw .notPermitted("this device may not change runs") }
        await settle()
        guard var run = runs[projectId] else { throw .notFound("no run of Project \(projectId)") }
        if run.arrangementWriteId == put.writeId {
            return RunArrangementResult(run: run.id, arrangementRevision: run.arrangementRevision)
        }
        let live = await liveTerminals()
        let view = await view(run, live: live)
        guard view.state != .ended else { throw .conflict("the run has ended", reason: RunRefusal.Reason.notRunning) }
        if case .device = caller {
            let members = view.slots.compactMap { $0.live.info }.filter { $0.state == .running }
            guard members.contains(where: { caller.controlProblem($0) == nil }) else {
                throw .notPermitted("this device may not control any of the run's terminals")
            }
        }
        guard let latest = runs[projectId], latest.id == run.id else { throw .notFound("no run of Project \(projectId)") }
        run = latest
        if run.arrangementWriteId == put.writeId {
            return RunArrangementResult(run: run.id, arrangementRevision: run.arrangementRevision)
        }
        guard run.arrangementRevision == put.ifRevision else {
            throw .conflict("the arrangement changed; it is at revision \(run.arrangementRevision)",
                            reason: RunRefusal.Reason.arrangement, revision: run.arrangementRevision)
        }
        run.arrangement = put.arrangement
        run.arrangementRevision += 1
        run.arrangementWriteId = put.writeId
        try commit(run)
        Self.logger.notice("runs: arrangement of \(projectId, privacy: .public) at \(run.arrangementRevision, privacy: .public), \(put.arrangement.utf8.count, privacy: .public) bytes")
        return RunArrangementResult(run: run.id, arrangementRevision: run.arrangementRevision)
    }

    // MARK: - End

    /// Ends every member this caller may end, after checking `run` (when named) and
    /// `membersRevision`. The run is `ending` meanwhile (it takes no members); it is `ended` only
    /// when none remains. Every end also drops expired remembered starts from their file.
    public func end(_ projectId: String, membersRevision: UInt64, run runID: String? = nil,
                    for caller: RunCaller) async throws -> RunEndResponse {
        let projectId = try Self.projectKey(projectId)
        guard caller.controlsOwn else { throw RunStoreError.notPermitted("this device may not end terminals") }
        await settle()
        pruneExpiredStarts()
        await acquire(projectId)
        defer { release(projectId) }
        guard let first = runs[projectId] else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        let live = await liveTerminals()
        let before = await view(first, live: live)
        guard Self.canSee(before, caller) else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        guard var run = runs[projectId], run.id == first.id else { throw RunStoreError.notFound("no run of Project \(projectId)") }
        if let runID, runID.lowercased() != run.id.lowercased() {
            Self.logger.notice("runs: end \(projectId, privacy: .public): names another run than \(run.id, privacy: .public); nothing ended")
            throw RunStoreError.conflict("the Project's run is another one now; nothing ended", reason: RunRefusal.Reason.otherRun)
        }
        if before.state == .ended || before.state == .lost {
            if run.phase != .ended {
                run.phase = .ended
                run.endedAt = now()
                run.arrangement = nil
                try commit(run)
            }
            return RunEndResponse(state: .ended, membersRevision: run.membersRevision, results: [], remaining: [])
        }
        guard run.membersRevision == membersRevision, run.membersRevision == first.membersRevision else {
            throw RunStoreError.conflict("the run's members changed; it is at revision \(run.membersRevision)",
                                         reason: RunRefusal.Reason.members, revision: run.membersRevision)
        }
        run.phase = .ending
        try commit(run)
        ending.insert(projectId)
        defer { ending.remove(projectId) }
        var results: [RunEndResult] = []
        var remaining: [String] = []
        for slot in before.slots {
            guard let info = slot.live.info, info.state == .running else {
                results.append(RunEndResult(slot: slot.stored.slot, terminal: slot.stored.terminal, outcome: RunEndResult.notRunning))
                continue
            }
            if let problem = caller.endProblem(info) {
                results.append(RunEndResult(slot: slot.stored.slot, terminal: info.id, outcome: RunEndResult.refused,
                                            error: Self.body(problem)))
                remaining.append(slot.stored.slot)
                continue
            }
            do {
                try await provider.terminate(info.id, by: caller.identity)
                endedByRuns.insert(info.id)
                results.append(RunEndResult(slot: slot.stored.slot, terminal: info.id, outcome: RunEndResult.ended))
            } catch PTYProviderError.notFound {
                results.append(RunEndResult(slot: slot.stored.slot, terminal: info.id, outcome: RunEndResult.notRunning))
            } catch {
                results.append(RunEndResult(slot: slot.stored.slot, terminal: info.id, outcome: RunEndResult.refused,
                                            error: Self.body(error)))
                remaining.append(slot.stored.slot)
            }
        }
        let members = Set(run.slots.compactMap(\.terminal))
        for stray in await provider.terminals() where stray.state == .running && stray.labels[ProjectRuns.runLabel] == run.id
            && !members.contains(stray.id) && caller.endProblem(stray) == nil {
            if (try? await provider.terminate(stray.id, by: caller.identity)) != nil { endedByRuns.insert(stray.id) }
        }
        guard var latest = runs[projectId], latest.id == run.id else {
            return RunEndResponse(state: remaining.isEmpty ? .ended : .running, membersRevision: run.membersRevision,
                                  results: results, remaining: remaining)
        }
        if remaining.isEmpty {
            latest.phase = .ended
            latest.endedAt = now()
            latest.arrangement = nil
        } else {
            latest.phase = .active
        }
        try commit(latest)
        Self.logger.notice("runs: end \(projectId, privacy: .public): \(results.count(where: { $0.outcome == RunEndResult.ended }), privacy: .public) ended, \(remaining.count, privacy: .public) remain")
        return RunEndResponse(state: remaining.isEmpty ? .ended : .running, membersRevision: latest.membersRevision, results: results,
                              remaining: remaining)
    }

    // MARK: - Leftovers

    /// Once, before the first request: a run stored `ending` was being ended when the server
    /// stopped. It is `ended` when none of its members runs, else `running` again.
    private func settle() async {
        if settling == nil { settling = Task { await self.settleEnding() } }
        await settling?.value
    }

    private func settleEnding() async {
        let leftovers = runs.values.filter { $0.phase == .ending }.map(\.projectId)
        guard !leftovers.isEmpty else { return }
        let live = await liveTerminals()
        for projectId in leftovers {
            guard var run = runs[projectId], run.phase == .ending, !ending.contains(projectId) else { continue }
            let running = run.slots.contains { $0.terminal.map { live[$0]?.state == .running } ?? false }
            if running {
                run.phase = .active
            } else {
                run.phase = .ended
                run.endedAt = run.endedAt ?? now()
                run.arrangement = nil
            }
            do {
                try commit(run)
                Self.logger.notice("runs: \(projectId, privacy: .public) was left ending; now \(running ? "running" : "ended", privacy: .public)")
            } catch {
                continue
            }
        }
    }

    // MARK: - Views

    struct SlotLive {
        var state: RunSlotState
        var exitCode: Int32?
        var info: TerminalInfo?
        var record: TerminalRecord?
    }

    struct SlotView {
        var stored: StoredSlot
        var live: SlotLive
    }

    struct RunView {
        var state: RunState
        var slots: [SlotView]
    }

    func liveTerminals() async -> [String: TerminalInfo] {
        let listed = await provider.terminals()
        seen.formUnion(listed.map(\.id))
        endedByRuns.formIntersection(listed.filter { $0.state == .running }.map(\.id))
        return Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A member's state: listed by the provider, else its record's, else the exit the store kept,
    /// else `exited` when this store saw it listed (it ended and was forgotten or cleaned up),
    /// else `lost`. Exits seen are kept in the run.
    func view(_ run: StoredRun, live: [String: TerminalInfo]) async -> RunView {
        let missing = run.slots.compactMap(\.terminal).filter { live[$0] == nil }
        let records = missing.isEmpty ? [:] : await provider.terminalRecords(missing)
        let slots = run.slots.map { stored -> SlotView in
            guard let id = stored.terminal else { return SlotView(stored: stored, live: SlotLive(state: .empty)) }
            if let info = live[id] {
                switch info.state {
                case .running: return SlotView(stored: stored, live: SlotLive(state: .running, info: info))
                case .exited(let code): return SlotView(stored: stored, live: SlotLive(state: .exited, exitCode: code, info: info))
                case .unknown: return SlotView(stored: stored, live: SlotLive(state: .lost, info: info))
                }
            }
            let record = records[id]
            switch record?.state {
            case .exited:
                return SlotView(stored: stored, live: SlotLive(state: .exited, exitCode: record?.exitCode ?? stored.exitCode, record: record))
            case .lost:
                return SlotView(stored: stored, live: SlotLive(state: .lost, record: record))
            default:
                break
            }
            if stored.exited == true || seen.contains(id) {
                return SlotView(stored: stored, live: SlotLive(state: .exited, exitCode: stored.exitCode, record: record))
            }
            return SlotView(stored: stored, live: SlotLive(state: .lost, record: record))
        }
        let state: RunState = switch run.phase {
        case .ended: .ended
        case .ending: .ending
        case .active:
            if slots.contains(where: { $0.live.state == .running }) { .running }
            else if slots.contains(where: { $0.live.state == .lost }) { .lost }
            else { .ended }
        }
        keepExits(run, slots)
        return RunView(state: state, slots: slots)
    }

    /// Writes the exits a view found into the stored run, so they outlast the terminals and records.
    private func keepExits(_ viewed: StoredRun, _ slots: [SlotView]) {
        guard var run = runs[viewed.projectId], run.id == viewed.id else { return }
        var changed = false
        for slot in slots where slot.live.state == .exited {
            guard let id = slot.stored.terminal, let index = run.slots.firstIndex(where: { $0.terminal == id }) else { continue }
            let code = slot.live.exitCode ?? run.slots[index].exitCode
            guard run.slots[index].exited != true || run.slots[index].exitCode != code else { continue }
            run.slots[index].exited = true
            run.slots[index].exitCode = code
            changed = true
        }
        guard changed else { return }
        try? commit(run)
    }

    static func canSee(_ view: RunView, _ caller: RunCaller) -> Bool {
        caller.controlsOwn || view.slots.contains { slot in
            guard slot.stored.terminal != nil else { return false }
            return caller.canSee(slot.live.info?.creator ?? slot.live.record?.creator)
        }
    }

    static func status(_ run: StoredRun, _ view: RunView, _ caller: RunCaller) -> RunStatus {
        var slots: [RunSlot] = []
        var connections: [String: RunConnection] = [:]
        var order: [String] = []
        var lastControlledAt: Date?
        for slot in view.slots {
            let info = slot.live.info, record = slot.live.record
            let tab = run.snapshot.tabs.first { $0.id == slot.stored.slot }
            let command = caller.controlsOwn ? tab?.command : nil
            guard slot.stored.terminal == nil || caller.canSee(info?.creator ?? record?.creator) else {
                slots.append(RunSlot(slot: slot.stored.slot, state: slot.live.state, exitCode: slot.live.exitCode, visible: false,
                                     command: command))
                continue
            }
            let title = info?.description ?? record?.description ?? slot.stored.title ?? tab?.title ?? info.map(\.title)
            slots.append(RunSlot(slot: slot.stored.slot, terminal: slot.stored.terminal, state: slot.live.state,
                                 exitCode: slot.live.exitCode, title: title, controller: info?.controller,
                                 controlledBy: info?.controlledBy, lastControlledAt: info?.lastControlledAt ?? record?.lastControlledAt,
                                 lastControlledBy: info?.lastControlledBy ?? record?.lastControlledBy,
                                 creator: info?.creator ?? record?.creator, command: command, inputNotTyped: info?.inputNotTyped,
                                 folder: restartFolder(run, slot.stored, tab: tab)))
            if let info, info.state == .running, let name = info.controller {
                let key = info.controlledBy.map { "\($0)" } ?? "name:\(name)"
                if connections[key] == nil {
                    connections[key] = RunConnection(controlledBy: info.controlledBy, name: name, slots: [])
                    order.append(key)
                }
                connections[key]?.slots.append(slot.stored.slot)
            }
            if let at = info?.lastControlledAt ?? record?.lastControlledAt, at > (lastControlledAt ?? .distantPast) { lastControlledAt = at }
        }
        let connected = order.compactMap { connections[$0] }
        return RunStatus(id: run.id, projectId: run.projectId, state: view.state, membersRevision: run.membersRevision,
                         snapshot: run.snapshot.summary, slots: slots, connected: connected,
                         lastConnectedAt: connected.isEmpty ? lastControlledAt : nil, arrangement: run.arrangement,
                         arrangementRevision: run.arrangementRevision, startedAt: run.startedAt, startedBy: run.startedBy,
                         endedAt: run.endedAt)
    }

    // MARK: - Helpers

    struct Resolved {
        var project: BelfryProject
        var revision: UInt64?
    }

    struct PlannedSlot {
        var slot: String
        var folder: String
        var title: String?
        var command: String?
    }

    private func resolve(_ definition: RunDefinition?, _ projectId: String) async throws -> Resolved? {
        guard let definition else { return nil }
        if let inline = definition.inline {
            let project: BelfryProject
            do {
                project = try BelfryProject(json: inline)
            } catch {
                throw RunStoreError.invalid("not a valid Project: \(error)")
            }
            if let problem = project.problems().first { throw RunStoreError.invalid("not a valid Project: \(problem)") }
            guard ProjectRuns.normalizedID(project.id) == projectId else {
                throw RunStoreError.invalid("not a valid Project: id: must be the run's Project id")
            }
            return Resolved(project: project)
        }
        guard let documents else { throw RunStoreError.conflict("this server keeps no Projects", reason: RunRefusal.Reason.changed) }
        let document: Document
        do {
            document = try await documents.get(BelfryProject.collection, projectId)
        } catch .notFound {
            throw RunStoreError.conflict("the Project isn't stored on this server", reason: RunRefusal.Reason.changed)
        } catch {
            throw RunStoreError.invalid(error.message)
        }
        guard document.revision == definition.revision else {
            throw RunStoreError.conflict("the Project changed; it is at revision \(document.revision)",
                                         reason: RunRefusal.Reason.changed, revision: document.revision)
        }
        do {
            return Resolved(project: try BelfryProject(json: document.body), revision: document.revision)
        } catch {
            throw RunStoreError.invalid("the stored Project can't be read: \(error)")
        }
    }

    static func approve(_ commands: [(slot: String, command: String)], typing: Bool, hash: String?) throws {
        guard typing, !commands.isEmpty || hash != nil else { return }
        guard hash?.lowercased() == ProjectRuns.commandsHash(commands) else {
            throw RunStoreError.conflict(hash == nil ? "commandsHash is required to run commands; show them and send their hash"
                                                     : "the commands changed since they were approved",
                                         reason: RunRefusal.Reason.commands)
        }
    }

    /// A start's own labels and tags: valid as a create's, and no `belfry.` keys.
    static func check(_ extras: RunExtras) throws(RunStoreError) {
        for labels in [extras.labels] + extras.slotLabels.values.map({ $0 }) {
            if let key = labels.keys.sorted().first(where: { $0.hasPrefix(ProjectRuns.reservedLabelPrefix) }) {
                throw .invalid("label \(key) is the server's; a start may not set belfry. labels")
            }
            if let problem = TerminalLabels.problem(with: labels) { throw .invalid(problem) }
        }
        if let problem = TerminalTags.problem(with: extras.tags) { throw .invalid(problem) }
    }

    /// Every slot's labels with the run's three fit a create; `slotLabels` names only these slots.
    static func check(_ extras: RunExtras, for slots: [String]) throws(RunStoreError) {
        if let unknown = extras.slotLabels.keys.sorted().first(where: { !slots.contains($0) }) {
            throw .invalid("slotLabels names \(unknown), which the start doesn't make")
        }
        for slot in slots {
            let labels = extras.labels(for: slot, runID: UUID().uuidString.lowercased(), projectId: UUID().uuidString.lowercased())
            if let problem = TerminalLabels.problem(with: labels) { throw .invalid(problem) }
        }
    }

    static func check(arrangement: String) throws(RunStoreError) {
        guard arrangement.utf8.count <= ProjectRuns.maxArrangementBytes else {
            throw .limit("an arrangement is at most \(ProjectRuns.maxArrangementBytes) bytes")
        }
        if let problem = DocumentsService.jsonProblem(arrangement, depth: ProjectRuns.arrangementDepth) {
            throw .invalid("the arrangement \(problem)")
        }
    }

    static func arrange(_ run: inout StoredRun, _ arrangement: String?) {
        guard let arrangement else { return }
        run.arrangement = arrangement
        run.arrangementRevision += 1
        run.arrangementWriteId = nil
    }

    private func create(_ plan: [PlannedSlot], runID: String, projectId: String, typing: Bool, extras: RunExtras,
                        request: RunStartRequest, for caller: RunCaller) async throws -> ([StoredSlot], [RunSlotResult]) {
        var slots: [StoredSlot] = []
        var results: [RunSlotResult] = []
        var index = 0
        while index < plan.count {
            let chunk = Array(plan[index..<min(index + BatchCreateTerminalsRequest.maxTerminals, plan.count)])
            index += chunk.count
            let creates = chunk.map { item in
                CreateTerminalRequest(workingDirectory: item.folder, columns: request.columns ?? 80, rows: request.rows ?? 24,
                                      labels: extras.labels(for: item.slot, runID: runID, projectId: projectId),
                                      purpose: .interactive, client: request.client, tags: extras.tags,
                                      description: item.title.flatMap { TerminalDescription.problem(with: $0) == nil ? $0 : nil },
                                      input: typing ? item.command.map { $0 + "\n" } : nil)
            }
            let outcomes: [BatchCreateResult]
            do {
                outcomes = try await TerminalBatch.create(BatchCreateTerminalsRequest(terminals: creates), defaultPurpose: .interactive,
                                                          for: caller.identity, provider: provider, limiter: limiter).results
            } catch {
                if results.isEmpty { throw error }
                outcomes = chunk.indices.map { TerminalBatch.result(for: error, index: $0) }
            }
            for (item, outcome) in zip(chunk, outcomes) {
                if let id = outcome.terminal?.terminal.id { seen.insert(id) }
                slots.append(StoredSlot(slot: item.slot, terminal: outcome.terminal?.terminal.id,
                                        folder: outcome.terminal?.terminal.workingDirectory ?? item.folder, title: item.title))
                results.append(RunSlotResult(slot: item.slot, status: outcome.status, terminal: outcome.terminal, error: outcome.error))
            }
        }
        return (slots, results)
    }

    /// Puts the run's labels on a terminal it took in; one with no room for them is left as is.
    private func label(_ terminal: TerminalInfo, runID: String, projectId: String, slot: String) async {
        var labels = terminal.labels
        labels[ProjectRuns.runLabel] = runID
        labels[ProjectRuns.projectLabel] = projectId
        labels[ProjectRuns.slotLabel] = slot
        guard labels != terminal.labels, TerminalLabels.problem(with: labels) == nil else { return }
        do {
            try await provider.annotate(terminal.id, .labels(labels))
        } catch {
            Self.logger.error("runs: can't label terminal \(terminal.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func requireRunning(_ run: StoredRun, live: [String: TerminalInfo]) throws {
        guard run.phase == .active, run.slots.contains(where: { $0.terminal.map { live[$0]?.state == .running } ?? false }) else {
            throw RunStoreError.conflict("the run isn't running", reason: RunRefusal.Reason.notRunning)
        }
    }

    /// Keeps at most `maxRuns`: to make room for one more, picks the oldest run that ended (by an
    /// end or by itself), else the oldest `lost` one, to drop when the new run is saved.
    private func makeRoom(for projectId: String, live: [String: TerminalInfo]) async throws -> String? {
        guard runs[projectId] == nil, runs.count >= ProjectRuns.maxRuns else { return nil }
        var ended: [StoredRun] = [], lost: [StoredRun] = []
        for run in runs.values {
            switch await view(run, live: live).state {
            case .ended: ended.append(run)
            case .lost: lost.append(run)
            default: break
            }
        }
        let oldest = { (runs: [StoredRun]) in runs.min { ($0.startedAt, $0.projectId) < ($1.startedAt, $1.projectId) } }
        guard let victim = oldest(ended) ?? oldest(lost) else {
            throw RunStoreError.limit("the server keeps at most \(ProjectRuns.maxRuns) runs")
        }
        return victim.projectId
    }

    private func commit(_ run: StoredRun, dropping: String? = nil) throws(RunStoreError) {
        if failsSaves { throw .failed("the runs couldn't be saved") }
        var next = runs
        if let dropping, dropping != run.projectId { next[dropping] = nil }
        next[run.projectId] = run
        if let url {
            do {
                let file = StoredRuns(version: Self.formatVersion, runs: next.values.sorted { $0.projectId < $1.projectId })
                try PrivateFile.write(try BelfryJSON.encoder().encode(file), to: url)
            } catch {
                Self.logger.error("runs: can't save: \(String(describing: error), privacy: .public)")
                throw .failed("the runs couldn't be saved")
            }
        }
        runs = next
    }

    private func acquire(_ projectId: String) async {
        guard busy.contains(projectId) else {
            busy.insert(projectId)
            return
        }
        await withCheckedContinuation { waiting[projectId, default: []].append($0) }
    }

    private func release(_ projectId: String) {
        if var queue = waiting[projectId], !queue.isEmpty {
            let next = queue.removeFirst()
            waiting[projectId] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            busy.remove(projectId)
        }
    }

    /// The store's key for a Project id: its UUID in lowercase.
    static func projectKey(_ id: String) throws(RunStoreError) -> String {
        guard let key = ProjectRuns.normalizedID(id) else { throw .invalid("a Project id is a UUID") }
        return key
    }

    static func isValidSlot(_ slot: String) -> Bool {
        DocumentsService.isValidID(slot) && TerminalLabels.problem(with: [ProjectRuns.slotLabel: slot]) == nil
    }

    static func body(_ error: any Error) -> ErrorBody {
        guard let error = error as? PTYProviderError else { return ErrorBody(error: "\(error)", code: BelfryErrorCode.internal) }
        return ErrorBody(error: BelfryServer.message(for: error), code: BelfryServer.code(for: error))
    }
}


// MARK: - Stored form

struct StoredRuns: Codable {
    var version: Int
    var runs: [StoredRun]
}

struct StoredRun: Codable, Sendable {
    enum Phase: String, Codable, Sendable {
        case active, ending, ended
    }

    var id: String
    var projectId: String
    var snapshot: StoredSnapshot
    var phase: Phase = .active
    var slots: [StoredSlot]
    var membersRevision: UInt64
    var arrangement: String?
    var arrangementRevision: UInt64 = 0
    var arrangementWriteId: String?
    var startedAt: Date
    var startedBy: DocumentWriter
    var endedAt: Date?
    /// The start's own labels and tags, for its terminals and later restarts (issue 0196).
    var extras: RunExtras?

    init(id: String, projectId: String, snapshot: StoredSnapshot, slots: [StoredSlot], membersRevision: UInt64, startedAt: Date,
         startedBy: DocumentWriter) {
        self.id = id
        self.projectId = projectId
        self.snapshot = snapshot
        self.slots = slots
        self.membersRevision = membersRevision
        self.startedAt = startedAt
        self.startedBy = startedBy
    }
}

struct StoredSnapshot: Codable, Sendable {
    struct Tab: Codable, Sendable {
        var id: String
        var title: String?
        var folder: String?
        var command: String?
    }

    var name: String
    var color: String?
    var icon: RunIcon?
    var folder: String
    var revision: UInt64?
    var tabs: [Tab]

    init(_ project: BelfryProject, revision: UInt64?) {
        name = project.name
        color = project.color
        icon = project.icon.map { RunIcon(symbol: $0.symbol, fallback: $0.fallback) }
        folder = project.folder
        self.revision = revision
        tabs = project.tabs.map { Tab(id: $0.id, title: $0.title, folder: $0.folder, command: $0.command) }
    }

    var summary: RunSnapshotSummary {
        RunSnapshotSummary(name: name, color: color, icon: icon, folder: folder, tabs: tabs.count, revision: revision)
    }

    /// The Tab's working directory: the Project's folder, plus the Tab's own when it has one.
    func folder(of tab: Tab) -> String {
        guard let relative = tab.folder else { return folder }
        return folder.hasSuffix("/") ? folder + relative : folder + "/" + relative
    }
}

struct StoredSlot: Codable, Sendable {
    var slot: String
    var terminal: String?
    /// Where its terminal started, for a rebuild of a slot that isn't a Tab.
    var folder: String?
    /// The name it was started with.
    var title: String?
    /// The store saw its terminal exit (issue 0196): it reads `exited`, not `lost`, once the
    /// terminal and its record are gone.
    var exited: Bool?
    var exitCode: Int32?

    init(slot: String, terminal: String? = nil, folder: String? = nil, title: String? = nil) {
        self.slot = slot
        self.terminal = terminal
        self.folder = folder
        self.title = title
    }
}

struct RunExtras: Codable, Sendable {
    var labels: [String: String] = [:]
    var slotLabels: [String: [String: String]] = [:]
    var tags: [String] = []

    var isEmpty: Bool { labels.isEmpty && slotLabels.isEmpty && tags.isEmpty }

    /// A slot's labels: the start's, the slot's over them, and the run's own over both.
    func labels(for slot: String, runID: String, projectId: String) -> [String: String] {
        var merged = labels.merging(slotLabels[slot] ?? [:]) { _, slotValue in slotValue }
        merged[ProjectRuns.runLabel] = runID
        merged[ProjectRuns.projectLabel] = projectId
        merged[ProjectRuns.slotLabel] = slot
        return merged
    }
}
