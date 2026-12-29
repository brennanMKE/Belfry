// GitDataService.swift

import BelfryProtocol
import BelfrySystem
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// `git/1` (see `GitService`): a `status` subscription per path, pushed as the repository
/// changes. Each path's producer first finds its toplevel (watching the path while it isn't in a
/// repository), then follows the one `GitRepositoryMonitor` for that toplevel, which every path
/// inside it shares: a folder watcher, a debounced and spaced scheduler, and the scans. Git runs
/// only through the injected `CommandRunner`, at an absolute path, with an explicit environment.
/// `diff` requests (`GitDiffRequest.swift`) run git on their own, off the scheduler. A path in a
/// protected location, judged from its text and then with symlinks followed, runs no git and
/// starts no watcher unless the subscription sets `touch`. Offered only to controlOwn. Paths are
/// never logged.
public final class GitDataService: DataService {
    public let name = DataServiceName.git
    public let version = GitService.version
    let home: String
    /// `home`'s spellings, for the protected-location check.
    let homes: [String]
    let lookup: LookupFileSystem
    private let runner: any CommandRunner
    private let repositories: GitRepositories
    let scanner: GitScanner
    private let known: KnownAccess?
    private let watchers: FolderWatcherFactory
    private let schedule: ScanSchedule
    private let rescans = GitRescans()

    public convenience init(runner: any CommandRunner, home: String, known: KnownAccess? = nil, clock: any DataClock = ContinuousDataClock(),
                            watchers: @escaping FolderWatcherFactory = FolderWatchers.system) {
        self.init(runner: runner, home: home, clock: clock, watchers: watchers, git: { GitExecutable.locate() },
                  now: { Date() }, known: known)
    }

    init(runner: any CommandRunner, home: String, clock: any DataClock, watchers: @escaping FolderWatcherFactory,
         git: @escaping @Sendable () -> String?, now: @escaping @Sendable () -> Date,
         timeout: Duration = .seconds(GitService.scanTimeoutSeconds), lookup: LookupFileSystem = .system,
         known: KnownAccess? = nil) {
        self.home = home
        self.known = known
        homes = ProtectedLocations.homeSpellings(home)
        self.lookup = lookup
        self.runner = runner
        self.watchers = watchers
        scanner = GitScanner(runner: runner, home: home, git: git, now: now, timeout: timeout, known: known)
        schedule = ScanSchedule(clock: clock, gate: ScanGate(limit: GitService.maxConcurrentScans),
                                debounce: .milliseconds(GitService.debounceMilliseconds),
                                minimumSpacing: .seconds(GitService.minimumScanSpacingSeconds),
                                maximumWait: .milliseconds(GitService.maxDebounceMilliseconds))
        repositories = GitRepositories(scanner: scanner, watchers: watchers, schedule: schedule)
    }

    /// Repositories being watched, one per toplevel.
    public var repositoryCount: Int {
        get async { await repositories.count }
    }

    public var features: [String] { [ServerCapability.gitRescan] }

    /// Scans and toplevel lookups run so far, for tests.
    var scansStarted: Int { schedule.gate.started }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == GitService.statusTopic else {
            throw DataError(code: .unknownRequest, message: "git/1 has one topic: status")
        }
        let params: GitStatusParams
        do {
            params = try (open.params ?? .object([:])).decode(GitStatusParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {path}")
        }
        guard let path = FilesService.expandedPath(params.path, home: home) else {
            throw DataError(code: .badParams, message: "a path is absolute or starts with ~/, at most \(FilesService.maxPathBytes) bytes")
        }
        if await leftUntouched(path, params) {
            return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: "untouched \(path)",
                                        interval: .seconds(1), updates: { Self.untouchedUpdates() })
        }
        let follower = GitPathFollower(path: path, scanner: scanner, watchers: watchers, schedule: schedule,
                                       repositories: repositories, rescans: rescans)
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: "status \(path)",
                                    interval: .seconds(1), updates: { follower.updates() })
    }

    /// `rescan`: every producer following the subscription's path scans (or looks its toplevel
    /// up) as soon as the schedule allows, and sends the result even if it is unchanged.
    func rescan(on open: DataOpen) async throws(DataError) -> JSONValue {
        guard let params = try? (open.params ?? .object([:])).decode(GitStatusParams.self),
              let path = FilesService.expandedPath(params.path, home: home) else {
            throw DataError(code: .badParams)
        }
        if await leftUntouched(path, params) {
            throw DataError(code: .needsPermissionOnServer, message: Self.untouchedMessage)
        }
        for phase in rescans.phases(of: path) {
            switch phase {
            case .starting: break
            case .resolving(let scheduler): await scheduler.rescan()
            case .following(let toplevel): await repositories.rescan(toplevel)
            }
        }
        return .object([:])
    }

    /// Whether `path` is in a protected location the subscription didn't ask to touch.
    func leftUntouched(_ path: String, _ params: GitStatusParams) async -> Bool {
        guard params.touch != true else { return false }
        if ProtectedLocations.mayPromptBeforeLookup(path, homes: homes, known: known) { return true }
        return await Self.walk(path, homes: homes, fileSystem: lookup, known: known)
    }

    static let walkLimit = Duration.seconds(FilesService.deadlineSeconds)

    /// `ProtectedLocations.mayPromptOnLookup` on a GCD thread, since an `lstat` on a hung mount
    /// can block; a walk still running at `walkLimit` counts as one that may prompt.
    static func walk(_ path: String, homes: [String], fileSystem: LookupFileSystem, known: KnownAccess? = nil) async -> Bool {
        let race = LockedValue<CheckedContinuation<Bool, Never>?>(nil)
        @Sendable func finish(_ verdict: Bool) {
            race.withLock { continuation in
                defer { continuation = nil }
                return continuation
            }?.resume(returning: verdict)
        }
        let timer = LockedValue<Task<Void, Never>?>(nil)
        let verdict = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            race.withLock { $0 = continuation }
            DispatchQueue.global(qos: .userInitiated).async {
                finish(ProtectedLocations.mayPromptOnLookup(path, homes: homes, fileSystem: fileSystem, known: known))
            }
            timer.withLock {
                $0 = Task {
                    guard (try? await Task.sleep(for: walkLimit)) != nil else { return }
                    logger.notice("git/1: the protected-location walk missed its limit")
                    finish(true)
                }
            }
        }
        timer.withLock { $0 }?.cancel()
        return verdict
    }

    /// The one update of a subscription left untouched; the stream stays open until it is closed.
    static func untouchedUpdates() -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let update = GitStatusUpdate(state: .scanFailed, failure: GitScanFailure(code: .needsPermissionOnServer,
                                                                                  message: untouchedMessage, accessUnknown: true))
        if let data = try? BelfryJSON.encoder().encode(update) { continuation.yield(data) }
        return stream
    }

    static let untouchedMessage = "macOS guards this folder with a privacy prompt; subscribe with touch to let the server run git there, which may show the prompt on its screen"

    /// Before a hand-off: every repository stops watching and every git child is killed and reaped.
    public func stop() async {
        await repositories.stopAll()
        await runner.stop()
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}

/// How often scans may run: the debounce and its cap, the spacing and the server-wide slots.
struct ScanSchedule: Sendable {
    let clock: any DataClock
    let gate: ScanGate
    let debounce: Duration
    let minimumSpacing: Duration
    /// The longest a burst of changes defers its scan, counted from its first change.
    var maximumWait: Duration = .milliseconds(GitService.maxDebounceMilliseconds)
}

// MARK: - Scanning

/// What one scan of a toplevel found, and the git folders to filter watcher events with.
struct GitScan: Sendable {
    var update: GitStatusUpdate
    var filter: GitWatchFilter?
}

/// Runs git for `git/1`. Every call is `git --no-optional-locks` with fsmonitor and hooks off,
/// an explicit environment (`HOME`, a fixed `PATH`, `LC_ALL=C`, `GIT_OPTIONAL_LOCKS=0`,
/// `GIT_TERMINAL_PROMPT=0`, no pager) and argv built here, never from a client.
struct GitScanner: Sendable {
    enum Resolution: Sendable, Equatable {
        case toplevel(String)
        case update(GitStatusUpdate)
    }

    let runner: any CommandRunner
    let home: String
    let git: @Sendable () -> String?
    let now: @Sendable () -> Date
    let timeout: Duration
    var known: KnownAccess?

    static let globalArguments = ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"]

    var environment: [String: String] {
        ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "GIT_OPTIONAL_LOCKS": "0",
         "GIT_TERMINAL_PROMPT": "0", "GIT_PAGER": "cat", "PAGER": "cat"]
    }

    /// The working tree `path` is in.
    func resolve(_ path: String) async -> Resolution? {
        guard let git = git() else { return .update(.scanFailed(.gitUnavailable, "git isn't installed on the server")) }
        let deadline = ContinuousClock.now + timeout
        switch await run(git, ["rev-parse", "--show-toplevel"], in: path, protectedPath: path, deadline: deadline) {
        case .interrupted: return nil
        case .failed(let update): return .update(update)
        case .output(let output):
            let toplevel = Self.singleLine(output)
            return toplevel.hasPrefix("/") ? .toplevel(toplevel) : .update(.notARepository)
        }
    }

    /// The status of the working tree at `toplevel`; nil when interrupted.
    func scan(_ toplevel: String) async -> GitScan? {
        guard let git = git() else { return GitScan(update: .scanFailed(.gitUnavailable, "git isn't installed on the server")) }
        let deadline = ContinuousClock.now + timeout
        func run(_ arguments: [String], limit: Int = CommandSpec.defaultStdoutLimit) async -> Output {
            await self.run(git, arguments, in: toplevel, protectedPath: toplevel, deadline: deadline, stdoutLimit: limit)
        }
        var folders: [String] = []
        switch await run(["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"]) {
        case .interrupted: return nil
        case .failed(let update): return GitScan(update: update)
        case .output(let output):
            let lines = Self.text(output).dropLast(Self.text(output).hasSuffix("\n") ? 1 : 0).split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count == 2 {
                folders = lines.map(String.init)
            } else {
                for flag in ["--git-dir", "--git-common-dir"] {
                    guard case .output(let one) = await run(["rev-parse", "--path-format=absolute", flag]) else { return nil }
                    folders.append(Self.singleLine(one))
                }
            }
        }
        let filter = GitWatchFilter(gitDirectory: folders[0], commonDirectory: folders[1])
        var superproject: String?
        if case .output(let output) = await run(["rev-parse", "--show-superproject-working-tree"]) {
            let path = Self.singleLine(output)
            superproject = path.isEmpty ? nil : (path as NSString).lastPathComponent
        }

        let porcelain: Data
        switch await run(["status", "--porcelain=v2", "--branch", "--show-stash", "-z"], limit: GitService.maxPorcelainBytes) {
        case .interrupted: return nil
        case .failed(let update): return GitScan(update: update, filter: filter)
        case .output(let output):
            porcelain = output
            known?.didRead(toplevel, homes: ProtectedLocations.homeSpellings(home))
        }
        var worktreeList = Data()
        switch await run(["worktree", "list", "--porcelain", "-z"]) {
        case .interrupted: return nil
        case .failed: break
        case .output(let output): worktreeList = output
        }

        var budget = GitListBudget()
        var parsed = GitPorcelainParser.parse(porcelain, budget: &budget)
        GitFingerprint.addWorkingTree(to: &parsed, toplevel: toplevel)
        var worktrees = GitWorktreeParser.parse(worktreeList, current: toplevel, budget: &budget)
        if !worktrees.contains(where: \.isCurrent),
           let index = worktrees.firstIndex(where: { !$0.isBare && Self.realPath($0.path) == toplevel }) {
            worktrees[index].isCurrent = true
        }
        let detached = parsed.isDetached && parsed.oid != "(initial)" ? parsed.oid : nil
        let status = GitRepositoryStatus(
            repoName: (toplevel as NSString).lastPathComponent, toplevel: toplevel, branch: parsed.branch,
            detachedSHA: detached, ahead: parsed.ahead, behind: parsed.behind, hasUpstream: parsed.hasUpstream,
            stashCount: parsed.stashCount, operation: Self.operation(in: filter.gitDirectory),
            isWorktree: filter.gitDirectory != filter.commonDirectory, submoduleParentName: superproject,
            conflicted: parsed.conflicted, staged: parsed.staged, unstaged: parsed.unstaged, untracked: parsed.untracked,
            worktrees: worktrees, scannedAt: now())
        return GitScan(update: GitStatusUpdate(state: .snapshot, status: status), filter: filter)
    }

    /// From the marker files in the git folder; git has already read it, so this never prompts.
    static func operation(in gitDirectory: String) -> GitOperation {
        func exists(_ name: String) -> Bool { access(gitDirectory + "/" + name, F_OK) == 0 }
        if exists("rebase-merge") || exists("rebase-apply") { return .rebase }
        if exists("CHERRY_PICK_HEAD") { return .cherryPick }
        if exists("MERGE_HEAD") { return .merge }
        return .none
    }

    enum Output {
        case output(Data)
        case failed(GitStatusUpdate)
        case interrupted
    }

    func run(_ git: String, _ arguments: [String], in folder: String, protectedPath: String,
             deadline: ContinuousClock.Instant, stdoutLimit: Int = CommandSpec.defaultStdoutLimit) async -> Output {
        switch await execute(git, arguments, in: folder, protectedPath: protectedPath, deadline: deadline, stdoutLimit: stdoutLimit) {
        case .interrupted: return .interrupted
        case .failed(let update): return .failed(update)
        case .finished(let result) where result.outcome == .exited(0): return .output(result.stdout)
        case .finished(let result):
            if result.outcome == .outputCapped, result.stdoutTruncated {
                return .failed(.scanFailed(.outputTooLarge, "git status wrote more than \(GitService.maxPorcelainBytes >> 20) MiB"))
            }
            return .failed(failure(result, protectedPath: protectedPath))
        }
    }

    enum Execution {
        /// It ran; it may still have failed.
        case finished(CommandResult)
        case failed(GitStatusUpdate)
        case interrupted
    }

    /// Runs git; a spawn failure, a kill at the deadline or an interruption is mapped here, any
    /// other ending is the caller's to judge.
    func execute(_ git: String, _ arguments: [String], in folder: String, protectedPath: String,
                 deadline: ContinuousClock.Instant, stdoutLimit: Int = CommandSpec.defaultStdoutLimit) async -> Execution {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let mayPrompt = ProtectedLocations.mayPromptBeforeLookup(protectedPath, homes: [home])
        guard remaining > .zero else { return .failed(timedOut(mayPrompt)) }
        let command = CommandSpec(executable: git, arguments: Self.globalArguments + arguments, environment: environment,
                                  workingDirectory: folder, timeout: remaining, stdoutLimit: stdoutLimit, stderrLimit: 16 << 10)
        let result: CommandResult
        do {
            result = try await runner.run(command)
        } catch {
            switch error {
            case .interrupted: return .interrupted
            case .spawnFailed(let code) where code == ENOENT || code == ENOTDIR: return .failed(.notARepository)
            case .spawnFailed(let code) where code == EPERM || code == EACCES:
                refused(protectedPath)
                return .failed(mayPrompt ? .scanFailed(.needsPermissionOnServer, Self.permissionMessage)
                                         : .scanFailed(.failed, "the server's user may not open this folder"))
            case .spawnFailed(let code):
                GitDataService.logger.error("git/1: spawn failed: errno \(code, privacy: .public)")
                return .failed(.scanFailed(.failed, "git couldn't be started"))
            case .invalidCommand:
                return .failed(.scanFailed(.failed, "git couldn't be started"))
            }
        }
        switch result.outcome {
        case .interrupted:
            return .interrupted
        case .timedOut:
            GitDataService.logger.notice("git/1: git killed at its deadline")
            return .failed(timedOut(mayPrompt))
        default:
            return .finished(result)
        }
    }

    /// What a run that ended badly means.
    func failure(_ result: CommandResult, protectedPath: String) -> GitStatusUpdate {
        if result.outcome == .outputCapped { return .scanFailed(.failed, "git wrote too many errors") }
        let message = Self.firstLine(result.stderr)
        if message.contains("not a git repository") || message.contains("must be run in a work tree") {
            return .notARepository
        }
        if message.contains("Operation not permitted") { refused(protectedPath) }
        if message.contains("Operation not permitted"), ProtectedLocations.mayPromptBeforeLookup(protectedPath, homes: [home]) {
            return .scanFailed(.needsPermissionOnServer, Self.permissionMessage)
        }
        GitDataService.logger.notice("git/1: git failed: \(String(describing: result.outcome), privacy: .public)")
        return .scanFailed(.failed, message.isEmpty ? "git failed" : message)
    }

    private func refused(_ path: String) {
        known?.wasRefused(LocalFileReader.resolve(path).resolved, homes: ProtectedLocations.homeSpellings(home))
    }

    private func timedOut(_ mayPrompt: Bool) -> GitStatusUpdate {
        mayPrompt ? .scanFailed(.needsPermissionOnServer, Self.permissionMessage)
                  : .scanFailed(.timedOut, "git took longer than \(GitService.scanTimeoutSeconds) s")
    }

    static let permissionMessage = "macOS is asking for permission on the server's screen, or it was refused"

    /// git keeps a linked worktree's path as it was given, which may go through a symlink.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    /// The output without its one trailing newline (a path may hold others).
    static func singleLine(_ data: Data) -> String {
        let text = text(data)
        return text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    /// The first non-empty stderr line, at most 512 bytes.
    static func firstLine(_ data: Data) -> String {
        let line = text(data).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var cut = Substring(line)
        while cut.utf8.count > 512 { cut = cut.dropLast() }
        return String(cut)
    }
}

// MARK: - Scheduling

/// The server's scan slots (`GitService.maxConcurrentScans`), handed out in order.
final class ScanGate: Sendable {
    private struct State {
        var running = 0
        var started = 0
        var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    }

    private let limit: Int
    private let state = Mutex(State())

    init(limit: Int) {
        self.limit = limit
    }

    var started: Int { state.withLock { $0.started } }
    var waiting: Int { state.withLock { $0.waiters.count } }

    /// False when the task was cancelled while waiting.
    func acquire() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let admitted = state.withLock { state -> Bool? in
                    if Task.isCancelled { return false }
                    guard state.running < limit else {
                        state.waiters.append((id, continuation))
                        return nil
                    }
                    state.running += 1
                    state.started += 1
                    return true
                }
                if let admitted { continuation.resume(returning: admitted) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0).continuation }
            }
            waiter?.resume(returning: false)
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard !state.waiters.isEmpty else {
                state.running -= 1
                return nil
            }
            state.started += 1
            return state.waiters.removeFirst().continuation
        }
        next?.resume(returning: true)
    }
}

/// Runs `work` at once, then again after each change: once changes have been quiet for the
/// debounce or the maximum wait has passed since the first of them, and no sooner than max(minimum spacing, twice the last run) after the last run
/// started. Changes during a run cause one more run. Each run holds a `ScanGate` slot.
actor ScanScheduler {
    private let schedule: ScanSchedule
    private let work: @Sendable (_ asked: Bool) async -> Void
    private var pending = true
    private var asked = false
    private var quietUntil: Duration?
    private var burstDeadline: Duration?
    private var nextStart: Duration = .zero
    private var parked: CheckedContinuation<Void, Never>?
    private var loop: Task<Void, Never>?
    private var stopped = false

    /// `work` is told whether a `rescan()` came since the last run started.
    init(schedule: ScanSchedule, work: @escaping @Sendable (_ asked: Bool) async -> Void) {
        self.schedule = schedule
        self.work = work
    }

    func start() {
        guard loop == nil, !stopped else { return }
        loop = Task { await run() }
    }

    func changed() {
        guard !stopped else { return }
        pending = true
        let now = schedule.clock.now
        quietUntil = now + schedule.debounce
        if burstDeadline == nil { burstDeadline = now + schedule.maximumWait }
        parked?.resume()
        parked = nil
    }

    /// Asks for a run as soon as the spacing (and any debounce under way) allows.
    func rescan() {
        guard !stopped else { return }
        pending = true
        asked = true
        parked?.resume()
        parked = nil
    }

    func stop() {
        stopped = true
        loop?.cancel()
        parked?.resume()
        parked = nil
    }

    private func run() async {
        let clock = schedule.clock
        while !stopped, !Task.isCancelled {
            guard pending else {
                await withCheckedContinuation { parked = $0 }
                continue
            }
            let settled = min(quietUntil ?? .zero, burstDeadline ?? .zero)
            let wake = max(settled, nextStart)
            if clock.now < wake {
                do { try await clock.sleep(until: wake) } catch { return }
                continue
            }
            pending = false
            quietUntil = nil
            burstDeadline = nil
            let asked = self.asked
            self.asked = false
            guard await schedule.gate.acquire() else { return }
            let started = clock.now
            await work(asked)
            schedule.gate.release()
            nextStart = started + max(schedule.minimumSpacing, (clock.now - started) * 2)
        }
    }
}

// MARK: - Repositories

/// One `GitRepositoryMonitor` per toplevel, shared by every path inside it, made on the first
/// follower and stopped when the last leaves.
actor GitRepositories {
    let scanner: GitScanner
    private let watchers: FolderWatcherFactory
    private let schedule: ScanSchedule
    private var monitors: [String: GitRepositoryMonitor] = [:]

    init(scanner: GitScanner, watchers: @escaping FolderWatcherFactory, schedule: ScanSchedule) {
        self.scanner = scanner
        self.watchers = watchers
        self.schedule = schedule
    }

    var count: Int { monitors.count }

    func rescan(_ toplevel: String) async {
        await monitors[toplevel]?.rescan()
    }

    /// The toplevel's snapshots, the newest first; ending the stream leaves.
    func follow(_ toplevel: String) async -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        while true {
            let monitor = monitors[toplevel] ?? GitRepositoryMonitor(
                toplevel: toplevel, scanner: scanner, watchers: watchers, schedule: schedule,
                stopped: { [weak self] monitor in await self?.forget(monitor) })
            monitors[toplevel] = monitor
            if await monitor.add(id, continuation) {
                continuation.onTermination = { _ in Task { await monitor.remove(id) } }
                return stream
            }
            if monitors[toplevel] === monitor { monitors[toplevel] = nil }
        }
    }

    private func forget(_ monitor: GitRepositoryMonitor) {
        if monitors[monitor.toplevel] === monitor { monitors[monitor.toplevel] = nil }
    }

    func stopAll() async {
        let all = Array(monitors.values)
        monitors.removeAll()
        for monitor in all { await monitor.stop() }
    }
}

/// Watches one working tree and its git folders and scans it when they change, sending each new
/// state to its listeners. A state equal to the last one (but for `scannedAt`) isn't sent again.
actor GitRepositoryMonitor {
    nonisolated let toplevel: String
    let scanner: GitScanner
    private let watchers: FolderWatcherFactory
    private let schedule: ScanSchedule
    private let stopped: @Sendable (GitRepositoryMonitor) async -> Void
    private var listeners: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var latest: (update: GitStatusUpdate, data: Data)?
    private var scheduler: ScanScheduler?
    private var watcher: (any FolderWatcher)?
    private var gitWatcher: (any FolderWatcher)?
    private var gitWatched: [String] = []
    private let filter = LockedValue<GitWatchFilter?>(nil)
    private var isStopped = false

    init(toplevel: String, scanner: GitScanner, watchers: @escaping FolderWatcherFactory, schedule: ScanSchedule,
         stopped: @escaping @Sendable (GitRepositoryMonitor) async -> Void) {
        self.toplevel = toplevel
        self.scanner = scanner
        self.watchers = watchers
        self.schedule = schedule
        self.stopped = stopped
    }

    /// False once stopped; the registry then makes a new monitor.
    func add(_ id: UUID, _ continuation: AsyncStream<Data>.Continuation) -> Bool {
        guard !isStopped else { return false }
        listeners[id] = continuation
        if let latest { continuation.yield(latest.data) }
        if scheduler == nil { start() }
        return true
    }

    func remove(_ id: UUID) async {
        listeners[id] = nil
        if listeners.isEmpty, !isStopped {
            stop()
            await stopped(self)
        }
    }

    func rescan() async {
        await scheduler?.rescan()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        Task { [scheduler] in await scheduler?.stop() }
        watcher?.stop()
        gitWatcher?.stop()
        watcher = nil
        gitWatcher = nil
        for continuation in listeners.values { continuation.finish() }
        listeners.removeAll()
    }

    private func start() {
        let scanner = self.scanner
        let toplevel = self.toplevel
        let scheduler = ScanScheduler(schedule: schedule) { [weak self] asked in
            guard let scan = await scanner.scan(toplevel) else { return }
            await self?.publish(scan, resend: asked)
        }
        self.scheduler = scheduler
        watcher = watch([toplevel], scheduler)
        Task { await scheduler.start() }
    }

    private func watch(_ paths: [String], _ scheduler: ScanScheduler) -> (any FolderWatcher)? {
        let filter = self.filter
        return watchers(paths) { changed in
            let relevant = filter.withLock { filter in changed.contains { filter?.isRelevant($0) ?? true } }
            if relevant { Task { await scheduler.changed() } }
        }
    }

    /// `resend` sends a state equal to the last one too, so a `rescan` is always answered.
    private func publish(_ scan: GitScan, resend: Bool) {
        guard !isStopped else { return }
        if let found = scan.filter {
            filter.withLock { $0 = found }
            let folders = Set([found.gitDirectory, found.commonDirectory])
            let outside = folders.filter { folder in
                folder != toplevel && !folder.hasPrefix(toplevel + "/") && !folders.contains { folder.hasPrefix($0 + "/") }
            }.sorted()
            if outside != gitWatched, let scheduler {
                gitWatcher?.stop()
                gitWatcher = outside.isEmpty ? nil : watch(outside, scheduler)
                gitWatched = outside
            }
        }
        var comparable = scan.update
        comparable.status?.scannedAt = .distantPast
        if var previous = latest?.update {
            previous.status?.scannedAt = .distantPast
            if previous == comparable, !resend { return }
        }
        let data: Data
        do {
            data = try BelfryJSON.encoder().encode(scan.update)
        } catch {
            GitDataService.logger.error("git/1: can't encode a status: \(String(describing: error), privacy: .public)")
            return
        }
        latest = (scan.update, data)
        for continuation in listeners.values { continuation.yield(data) }
    }
}

// MARK: - Paths

/// One path's snapshots: `loading`, then, until the path is in a working tree, the lookup's
/// answer (re-checked when the path changes), then its repository's snapshots.
struct GitPathFollower: Sendable {
    let path: String
    let scanner: GitScanner
    let watchers: FolderWatcherFactory
    let schedule: ScanSchedule
    let repositories: GitRepositories
    let rescans: GitRescans

    func updates() -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let phase = LockedValue<GitRescans.Phase>(.starting)
        let id = rescans.add(path, phase)
        let task = Task { await follow(continuation, phase) }
        let rescans = self.rescans, path = self.path
        continuation.onTermination = { _ in
            task.cancel()
            rescans.remove(path, id)
        }
        return stream
    }

    private func follow(_ continuation: AsyncThrowingStream<Data, any Error>.Continuation,
                        _ phase: LockedValue<GitRescans.Phase>) async {
        let encoder = BelfryJSON.encoder()
        guard let loading = try? encoder.encode(GitStatusUpdate.loading) else { return }
        continuation.yield(loading)
        guard let toplevel = await findToplevel(continuation, phase) else { return }
        phase.withLock { $0 = .following(toplevel) }
        for await data in await repositories.follow(toplevel) {
            continuation.yield(data)
        }
        if !Task.isCancelled { continuation.finish(throwing: DataEnded(reason: .failed, message: "the server stopped watching")) }
    }

    /// Looks the toplevel up, again each time the path changes, until there is one; sends what
    /// each failed lookup found. Nil when cancelled.
    private func findToplevel(_ continuation: AsyncThrowingStream<Data, any Error>.Continuation,
                              _ phase: LockedValue<GitRescans.Phase>) async -> String? {
        let (found, foundContinuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let last = LockedValue<GitStatusUpdate?>(nil)
        let scanner = self.scanner
        let path = self.path
        let scheduler = ScanScheduler(schedule: schedule) { asked in
            switch await scanner.resolve(path) {
            case nil: return
            case .toplevel(let toplevel):
                foundContinuation.yield(toplevel)
                foundContinuation.finish()
            case .update(let update):
                let changed = last.withLock { last in
                    defer { last = update }
                    return last != update
                }
                if changed || asked, let data = try? BelfryJSON.encoder().encode(update) { continuation.yield(data) }
            }
        }
        let watcher = watchers([path]) { _ in Task { await scheduler.changed() } }
        phase.withLock { $0 = .resolving(scheduler) }
        await scheduler.start()
        var toplevel: String?
        for await value in found {
            toplevel = value
            break
        }
        await scheduler.stop()
        watcher?.stop()
        return toplevel
    }
}

/// What each live path producer is doing, so a `rescan` request, which knows only its
/// subscription's path, can reach the scheduler that path's updates come from.
final class GitRescans: Sendable {
    enum Phase: Sendable {
        case starting
        case resolving(ScanScheduler)
        case following(String)
    }

    private let producers = Mutex<[String: [UUID: LockedValue<Phase>]]>([:])

    func add(_ path: String, _ phase: LockedValue<Phase>) -> UUID {
        let id = UUID()
        producers.withLock { $0[path, default: [:]][id] = phase }
        return id
    }

    func remove(_ path: String, _ id: UUID) {
        producers.withLock { producers in
            producers[path]?[id] = nil
            if producers[path]?.isEmpty == true { producers[path] = nil }
        }
    }

    func phases(of path: String) -> [Phase] {
        producers.withLock { $0[path].map { Array($0.values) } ?? [] }.map { $0.withLock { $0 } }
    }
}

/// A value behind a lock that closures can share.
final class LockedValue<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    init(_ value: Value) {
        mutex = Mutex(value)
    }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        mutex.withLock { body(&$0) }
    }
}
