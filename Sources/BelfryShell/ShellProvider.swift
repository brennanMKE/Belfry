// ShellProvider.swift

import BelfryProtocol
import BelfryServer
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
#if canImport(os)
import os
#endif

/// A `PTYProvider` that runs real processes on PTYs, as the user running it: their login shell,
/// or a command through that shell. The one provider in this package that spawns processes;
/// `belfry-host` uses it. Output is kept as scrollback for replay, never logged.
public actor ShellProvider: LocalPTYProvider {
    public struct Configuration: Sendable {
        public var shell: String
        /// Start the shell as a login shell, so it reads the user's profile.
        public var loginShell: Bool
        public var environment: [String: String]
        public var homeDirectory: String
        /// How much of each terminal's newest output is kept for replay and `since` (issue 0192),
        /// clamped to `scrollbackRange`. Output may run a quarter over it between cuts.
        public var scrollbackLimit: Int
        /// Time between SIGHUP, SIGTERM and SIGKILL when a terminal is ended.
        public var terminateGrace: Duration
        /// What one attachment may have queued before its client is cut off.
        public var outputLimits: FrameOutlet.Limits
        /// The hard ceiling on running terminals; each holds a PTY, and the system has a few
        /// hundred. Past it creates throw `BelfryLimitRefusal.atCapacity` (503). Kept at or above
        /// the servers' `TerminalLimits.activeServer`, so their 429s come first.
        public var maxTerminals: Int
        /// How much of ended terminals is kept, and how many.
        public var endedRetention: EndedTerminalRetention
        /// When each terminal's foreground process and working directory are read.
        public var processSampling: ProcessSampling
        /// Called with every terminal when one starts, exits, is forgotten, changes its title or is annotated.
        /// Runs on the provider's actor, so calls arrive in order; keep it quick.
        public var onChange: (@Sendable ([TerminalInfo]) -> Void)?
        /// Where terminal records are kept (issue 0097): written when a terminal starts, its labels
        /// change, it exits or is forgotten, and at a hand-off. Nil keeps none beyond the list.
        public var records: TerminalRecordStore?
        /// How far a running terminal's activity may run ahead of its record before the record is
        /// rewritten (issue 0113): bounds both disk writes and how stale a `lost` record's times are.
        public var recordActivityInterval: TimeInterval = 300
        /// `CreateTerminalRequest.input` is typed as pastes once the shell turns bracketed paste on
        /// (issue 0242). When the terminal has printed nothing for this long (since the spawn or
        /// its latest output) without turning it on, the input is typed as keystrokes instead,
        /// all of it at once (issue 0185's behaviour).
        public var typedInputFallback: Duration = .seconds(3)
        /// The longest wait for bracketed paste, however much the terminal prints; then the input
        /// is typed as keystrokes.
        public var typedInputFallbackLimit: Duration = .seconds(10)
        /// The clock for `typedInputFallback` and `typedInputFallbackLimit`.
        public var typedInputClock: any DataClock = ContinuousDataClock()
        /// The most input a terminal may have waiting to be written to its PTY (issue 0191).
        /// Input outside a bracketed paste that would go over it is refused frame by frame.
        public var inputLimit: Int = ShellProvider.defaultInputLimit
        /// A paste is admitted at its `ESC[200~` only if a paste this large still fits under
        /// `inputLimit`; then all of it is written, else none of it.
        public var maxPasteBytes: Int = ShellProvider.defaultMaxPasteBytes
        /// The most scrollback a hand-off carries, all terminals together (issue 0192): every
        /// terminal is paused while the state is encoded, which takes about a second per 300 MiB.
        /// Past it the largest scrollbacks are cut to an equal share, newest output kept.
        public var handoffScrollbackBudget: Int = ShellProvider.defaultHandoffScrollbackBudget

        public init(shell: String, loginShell: Bool, environment: [String: String], homeDirectory: String,
                    scrollbackLimit: Int = ShellProvider.defaultScrollbackLimit, terminateGrace: Duration = .seconds(2),
                    outputLimits: FrameOutlet.Limits = FrameOutlet.Limits(), maxTerminals: Int = 128,
                    endedRetention: EndedTerminalRetention = EndedTerminalRetention(),
                    processSampling: ProcessSampling = ProcessSampling(),
                    onChange: (@Sendable ([TerminalInfo]) -> Void)? = nil, records: TerminalRecordStore? = nil) {
            self.records = records
            self.shell = shell
            self.loginShell = loginShell
            self.environment = environment
            self.homeDirectory = homeDirectory
            self.scrollbackLimit = scrollbackLimit
            self.terminateGrace = terminateGrace
            self.outputLimits = outputLimits
            self.maxTerminals = maxTerminals
            self.endedRetention = endedRetention
            self.processSampling = processSampling
            self.onChange = onChange
        }

        /// The current user's login shell with a minimal environment; the shell's profile fills
        /// in the rest, as in a new Terminal window.
        public static func currentUser() -> Configuration {
            let process = ProcessInfo.processInfo.environment
            var shell = process["SHELL"] ?? "/bin/zsh"
            var home = NSHomeDirectory()
            var user = NSUserName()
            if let entry = getpwuid(getuid()) {
                shell = String(cString: entry.pointee.pw_shell)
                home = String(cString: entry.pointee.pw_dir)
                user = String(cString: entry.pointee.pw_name)
            }
            var environment = [
                "HOME": home, "USER": user, "LOGNAME": user, "SHELL": shell,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "Belfry",
                "LANG": process["LANG"] ?? Self.defaultLanguage,
            ]
            if let tmp = process["TMPDIR"] { environment["TMPDIR"] = tmp }
            return Configuration(shell: shell, loginShell: true, environment: environment, homeDirectory: home)
        }

        /// Under systemd a host often has no LANG; Debian always has C.UTF-8, not always en_US.UTF-8.
        #if os(Linux)
        static let defaultLanguage = "C.UTF-8"
        #else
        static let defaultLanguage = "en_US.UTF-8"
        #endif
    }

    public static let defaultInputLimit = 64 << 20
    public static let defaultMaxPasteBytes = 16 << 20
    /// Output kept per terminal by default (issue 0192): a program like Claude Code prints 1 MiB
    /// quickly. 64 terminals at 4 MiB is 256 MiB at worst.
    public static let defaultScrollbackLimit = 4 << 20
    /// 64 terminals at the default `scrollbackLimit`.
    public static let defaultHandoffScrollbackBudget = 256 << 20
    /// What `Configuration.scrollbackLimit` may be.
    public static let scrollbackRange = 1...(16 << 20)

    static func clampScrollback(_ bytes: Int) -> Int {
        min(max(bytes, scrollbackRange.lowerBound), scrollbackRange.upperBound)
    }

    private struct Session {
        var info: TerminalInfo
        /// Nil for a record restored from a hand-off after its process had ended.
        let process: PTYProcess?
        let secrets: ProcessSecrets
        var clientMetadata: String?
        var scrollback = Data()
        /// Output was dropped from the front of `scrollback`.
        var trimmed = false
        /// The modes as of `scrollback`'s first byte: followed through the output dropped from
        /// its front (issue 0192).
        var modes = TerminalModes()
        /// Each client's `sequencedInput` progress (issue 0192).
        var inputLedger = InputLedger()
        /// Every byte of output ever appended to `scrollback`; `scrollback` ends at this offset.
        var outputOffset: UInt64 = 0
        var attachments: [UUID: ShellAttachment] = [:]
        var controller: UUID?
        var grid: TerminalGrid
        var ending: Task<Void, Never>?
        /// Order of exit, for evicting the oldest ended first.
        var endedOrder: Int?
        /// The signal that ended it, for its record.
        var exitSignal: Int32?
        /// The output and input times last written to its record.
        var recordedOutputAt: Date?
        var recordedInputAt: Date?
        /// The sampling clock's time of the latest output not yet followed by a sample.
        var outputAt: Duration?
        /// Waits for output to go quiet, then samples.
        var quietWait: Task<Void, Never>?
        /// Samples every interval while a client is attached.
        var ticker: Task<Void, Never>?
        /// `CreateTerminalRequest.input` not typed yet, and the wait that types it as keystrokes
        /// when bracketed paste doesn't come on. Never logged.
        var pendingInput: Data?
        var inputFallback: Task<Void, Never>?
        /// Follows the output for bracketed paste while input waits (issue 0242).
        var pasteWatch = BracketedPasteWatch()
        /// The shell has turned bracketed paste on: the rest of the input goes a line per prompt,
        /// with no fallback.
        var inputPasting = false
        /// The `typedInputClock` time of the latest output while the input waits.
        var inputQuietSince: Duration = .zero
        /// The controller's input so far: an open paste, the limit (issue 0191).
        var inputGate = InputGate(limit: ShellProvider.defaultInputLimit, maxPaste: ShellProvider.defaultMaxPasteBytes)

        mutating func stopSampling() {
            quietWait?.cancel()
            ticker?.cancel()
            quietWait = nil
            ticker = nil
            outputAt = nil
        }
    }

    private let configuration: Configuration
    private var sessions: [String: Session] = [:]
    private var exits = 0
    private var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Set from `prepareHandoff()` until `cancelHandoff()`: no creates or attaches.
    private var handingOff = false
    /// Terminals whose `.paused` (or end of events) has been handled, and who waits for it.
    private var quiet: Set<String> = []
    private var quietWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    /// Attachments `prepareHandoff()` ended whose server hasn't detached them yet, and who waits.
    private var endingStreams: Set<UUID> = []
    private var endingStreamsWaiter: CheckedContinuation<Void, Never>?
    private var logger: Logger { BelfryLogging.logger("ShellProvider") }

    public init(configuration: Configuration = .currentUser()) {
        var configuration = configuration
        configuration.scrollbackLimit = Self.clampScrollback(configuration.scrollbackLimit)
        self.configuration = configuration
    }

    public func terminals() async -> [TerminalInfo] {
        sessions.values.map(\.info).sorted { $0.createdAt < $1.createdAt }
    }

    public nonisolated var reportsTerminalChanges: Bool { true }

    public func terminalChanges() async -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in Task { await self?.stopWatching(id) } }
        watchers[id] = continuation
        continuation.yield()
        return stream
    }

    private func stopWatching(_ id: UUID) {
        watchers[id] = nil
    }

    /// Live `terminalChanges()` streams, for tests.
    var watcherCount: Int { watchers.count }

    /// Something in `terminals()` changed. Safe before the change is stored in `sessions`, as long
    /// as nothing suspends in between: a watcher reads `terminals()` on this actor.
    private func tellWatchers() {
        for watcher in watchers.values { watcher.yield() }
    }

    public func endingTerminals() async -> Set<String> {
        Set(sessions.values.filter { $0.ending != nil && $0.info.state == .running }.map(\.info.id))
    }

    public func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        guard request.kind == .terminal else {
            throw PTYProviderError.conflict("this server can't host \(request.kind.rawValue) processes")
        }
        try checkHandingOff()
        try checkCapacity()
        let id = Self.makeID()
        let grid = TerminalGrid(columns: Self.clamp(request.columns, default: 80, max: StreamGate.maxGridCells),
                                rows: Self.clamp(request.rows, default: 24, max: StreamGate.maxGridCells),
                                pixelWidth: Self.clamp(request.pixelWidth, default: 0),
                                pixelHeight: Self.clamp(request.pixelHeight, default: 0))
        let shellName = (configuration.shell as NSString).lastPathComponent
        var arguments: [String]
        if let command = request.command, !command.isEmpty {
            arguments = [shellName] + (configuration.loginShell ? ["-l"] : []) + ["-c", command]
        } else {
            arguments = [configuration.loginShell ? "-" + shellName : shellName]
        }
        let secrets = ProcessSecrets.generate()
        let number = nextNumber()
        var environment = configuration.environment
        environment[BelfryEnvironment.terminalID] = id
        environment[BelfryEnvironment.terminalNumber] = String(number)
        for scope in Set(request.exportSecrets) {
            environment[BelfryEnvironment.name(for: scope)] = secrets.secret(scope).value
        }
        let directory = Self.workingDirectory(request.workingDirectory, home: configuration.homeDirectory)
        if let problem = Self.startFolderProblem(directory) { throw PTYProviderError.invalidRequest(problem) }
        let process = try spawn(configuration.shell, arguments, environment, directory, grid)
        let info = TerminalInfo(id: id, title: request.command ?? shellName, workingDirectory: directory,
                                command: request.command ?? shellName, pid: process.pid, createdAt: Date(),
                                columns: Int(grid.columns), rows: Int(grid.rows), pixelWidth: Int(grid.pixelWidth),
                                pixelHeight: Int(grid.pixelHeight), creator: client.creator,
                                client: client.appName(declared: request.client), labels: request.labels,
                                tags: TerminalTags.normalized(request.tags), description: request.description, kind: request.kind,
                                controllerPolicy: request.controllerPolicy, purpose: request.purpose ?? .interactive,
                                foregroundPid: process.pid, number: number,
                                executable: TerminalInfo.cleanExecutable(configuration.shell))
        start(Session(info: info, process: process, secrets: secrets, grid: grid,
                      pendingInput: request.input.map { Data($0.utf8) }))
        if request.input != nil { armTypedInput(id) }
        logger.notice("\(LogText.terminalCreated(info), privacy: .public)")
        return CreatedTerminal(terminal: info, secrets: secrets)
    }

    public nonisolated var typesInput: Bool { true }

    public nonisolated var pastesInput: Bool { true }

    /// Starts waiting for the shell to turn bracketed paste on; past `typedInputFallback` of quiet
    /// or `typedInputFallbackLimit` in all, the input is typed as keystrokes. Nothing to wait for
    /// once the shell has shown it pastes: the next line goes at its next prompt.
    private func armTypedInput(_ id: String) {
        guard var session = sessions[id], session.pendingInput != nil else { return }
        session.inputFallback?.cancel()
        session.inputFallback = nil
        if !session.inputPasting {
            let now = configuration.typedInputClock.now
            session.inputQuietSince = now
            session.inputFallback = typeInputWhenNoPaste(id, latest: now + configuration.typedInputFallbackLimit)
        }
        sessions[id] = session
    }

    private func typeInputWhenNoPaste(_ id: String, latest: Duration) -> Task<Void, Never> {
        let clock = configuration.typedInputClock
        let quiet = configuration.typedInputFallback
        return Task {
            while true {
                guard let since = sessions[id]?.inputQuietSince else { return }
                do {
                    try await clock.sleep(until: min(since + quiet, latest))
                } catch {
                    return
                }
                guard var session = sessions[id], session.pendingInput != nil, !session.inputPasting else { return }
                let now = clock.now
                guard now >= session.inputQuietSince + quiet || now >= latest else { continue }
                session.inputFallback = nil
                if let input = session.pendingInput, session.info.state == .running {
                    if let reason = InputNotTyped.problem(with: input) {
                        let skipped = InputNotTyped(reason: reason, bytes: input.count)
                        session.info.inputNotTyped = skipped
                        send(.metadata(TerminalMetadata(inputNotTyped: skipped)), to: Array(session.attachments.keys), in: &session)
                        session.pendingInput = nil
                        sessions[id] = session
                        logger.notice("terminal \(id, privacy: .public): typed input left untyped, \(reason, privacy: .public), \(input.count, privacy: .public) bytes")
                        changed()
                        return
                    }
                    session.process?.write(input)
                }
                session.pendingInput = nil
                sessions[id] = session
                return
            }
        }
    }

    /// Follows output for bracketed paste while input waits: each time the shell turns it on,
    /// its next line is typed as a paste (issue 0242). Only while the shell itself is the
    /// foreground group: a program it runs that turns bracketed paste on (an editor, an agent,
    /// `ssh`) gets nothing, and the line waits for the shell's next prompt.
    private func followTypedInput(_ bytes: Data, in session: inout Session) {
        guard session.pendingInput != nil else { return }
        if session.pasteWatch.feed(bytes) > 0, session.process?.leadsForeground() == true {
            session.inputPasting = true
            session.inputFallback?.cancel()
            session.inputFallback = nil
            guard let input = session.pendingInput, session.info.state == .running else { return }
            let next = TypedInput.nextLine(of: input)
            session.process?.write(next.bytes)
            session.pendingInput = next.rest
        } else if !session.inputPasting {
            session.inputQuietSince = configuration.typedInputClock.now
        }
    }

    private static func dropTypedInput(_ session: inout Session) {
        session.inputFallback?.cancel()
        session.inputFallback = nil
        session.pendingInput = nil
    }

    /// The lowest number no listed terminal holds (issue 0143).
    private func nextNumber() -> Int {
        let taken = Set(sessions.values.compactMap(\.info.number))
        var number = 1
        while taken.contains(number) { number += 1 }
        return number
    }

    public nonisolated var numbersTerminals: Bool { true }

    public nonisolated var reportsEndTimes: Bool { true }

    public nonisolated var releasesControl: Bool { true }

    public func releaseControl(_ id: String) async throws {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        guard let controller = session.controller, let attachment = session.attachments.removeValue(forKey: controller) else {
            throw PTYProviderError.conflict("nobody controls terminal \(id)")
        }
        attachment.outlet.yield(.error(BelfryCloseReason.detached))
        attachment.outlet.finish()
        Self.releaseControl(&session)
        Self.updateCounts(&session)
        announceControl(in: &session)
        if session.attachments.isEmpty {
            session.ticker?.cancel()
            session.ticker = nil
        }
        sessions[id] = session
        saveRecord(id)
        logger.notice("terminal \(id, privacy: .public): controller released")
    }

    private func checkHandingOff() throws(PTYProviderError) {
        if handingOff { throw .conflict(ShellProvider.restartingReason) }
    }

    private func checkCapacity() throws(BelfryLimitRefusal) {
        guard sessions.values.count(where: { $0.info.state == .running }) < configuration.maxTerminals else {
            throw .atCapacity
        }
    }

    private func spawn(_ path: String, _ arguments: [String], _ environment: [String: String], _ directory: String,
                       _ grid: TerminalGrid) throws(PTYProviderError) -> PTYProcess {
        do {
            return try PTYProcess(path: path, arguments: arguments,
                                  environment: environment.map { "\($0.key)=\($0.value)" }.sorted(),
                                  workingDirectory: directory, grid: grid)
        } catch {
            let code = switch error { case .failed(let code): code }
            logger.error("spawn failed: \(String(cString: strerror(code)), privacy: .public)")
            throw .spawnFailed(String(cString: strerror(code)))
        }
    }

    private func start(_ session: Session) {
        var session = session
        session.inputGate = InputGate(limit: configuration.inputLimit, maxPaste: configuration.maxPasteBytes)
        let id = session.info.id
        sessions[id] = session
        saveRecord(id)
        changed()
        guard let process = session.process else { return }
        Task { [process] in
            for await event in process.events {
                self.handle(event, terminal: id)
                if case .output(let bytes) = event { process.consumed(bytes.count) }
            }
            self.quiesced(id)
        }
    }

    /// Runs `request.arguments` as given, with `createEnvironment` plus the `BelfryEnvironment`
    /// names. `argv[0]` without a slash is looked up on that environment's `PATH`. Never logs
    /// argv or env.
    public func createLocal(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        guard request.kind == .terminal else {
            throw PTYProviderError.conflict("this server can't host \(request.kind.rawValue) processes")
        }
        try checkHandingOff()
        try checkCapacity()
        let id: String
        if let wanted = request.id {
            guard Self.isValidID(wanted) else {
                throw PTYProviderError.invalidRequest("an id is 1-64 letters, digits, - or _")
            }
            guard sessions[wanted] == nil else { throw PTYProviderError.conflict("terminal \(wanted) exists") }
            id = wanted
        } else {
            id = Self.makeID()
        }
        let grid = TerminalGrid(columns: Self.clamp(request.columns, default: 80, max: StreamGate.maxGridCells),
                                rows: Self.clamp(request.rows, default: 24, max: StreamGate.maxGridCells),
                                pixelWidth: Self.clamp(request.pixelWidth, default: 0),
                                pixelHeight: Self.clamp(request.pixelHeight, default: 0))
        let secrets = ProcessSecrets.generate()
        let number = nextNumber()
        var environment = createEnvironment(request.environment)
        environment[BelfryEnvironment.terminalID] = id
        environment[BelfryEnvironment.terminalNumber] = String(number)
        for scope in Set(request.exportSecrets) {
            environment[BelfryEnvironment.name(for: scope)] = secrets.secret(scope).value
        }
        let directory = Self.workingDirectory(request.workingDirectory, home: configuration.homeDirectory)
        if let problem = Self.startFolderProblem(directory) { throw PTYProviderError.invalidRequest(problem) }
        guard let program = Self.resolve(request.arguments[0], path: environment["PATH"], in: directory) else {
            throw PTYProviderError.invalidRequest("program not found")
        }
        let process = try spawn(program, request.arguments, environment, directory, grid)
        let display = request.displayName ?? (request.arguments[0] as NSString).lastPathComponent
        let info = TerminalInfo(id: id, title: display, workingDirectory: directory, command: display, pid: process.pid,
                                createdAt: Date(), columns: Int(grid.columns), rows: Int(grid.rows),
                                pixelWidth: Int(grid.pixelWidth), pixelHeight: Int(grid.pixelHeight),
                                creator: client.creator, client: client.appName(declared: nil), labels: request.labels,
                                tags: TerminalTags.normalized(request.tags), description: request.terminalDescription,
                                kind: request.kind, controllerPolicy: request.controllerPolicy, purpose: request.purpose ?? .agent,
                                foregroundPid: process.pid, number: number, parent: request.parent,
                                executable: TerminalInfo.cleanExecutable(program))
        start(Session(info: info, process: process, secrets: secrets, clientMetadata: request.clientMetadata, grid: grid))
        logger.notice("\(LogText.terminalCreated(info), privacy: .public)")
        return CreatedTerminal(terminal: info, secrets: secrets)
    }

    /// A local create.s environment (issue 0207): the base a shell gets, without Belfry.s id,
    /// number and secrets, with the request.s values on top. `BROWSER` is left out too (issue
    /// 0168): a local client such as Batty on this Mac answers no `open/1`, so `$BROWSER <url>`
    /// would fail where the Mac.s own browser should open it.
    func createEnvironment(_ requested: [String: String]) -> [String: String] {
        var environment = configuration.environment
        for name in [BelfryEnvironment.terminalID, BelfryEnvironment.terminalNumber,
                     BelfryEnvironment.statusSecret, BelfryEnvironment.controlSecret, "BROWSER"] {
            environment[name] = nil
        }
        return environment.merging(requested) { _, request in request }
    }

    public func signal(_ id: String, _ signal: Int32, by client: ClientIdentity) async throws {
        guard let session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        session.process?.signal(signal)
    }

    public func clientMetadata(for id: String) async throws -> String? {
        guard let session = sessions[id] else { throw PTYProviderError.notFound(id) }
        return session.clientMetadata
    }

    public func setClientMetadata(_ id: String, _ metadata: String?) async throws {
        guard sessions[id] != nil else { throw PTYProviderError.notFound(id) }
        sessions[id]?.clientMetadata = metadata
    }

    public func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        let frame: StreamFrame
        switch annotation {
        case .labels(let labels):
            session.info.labels = labels
            frame = .metadata(TerminalMetadata(labels: labels))
        case .attention(let attention):
            if attention != session.info.attention { session.info.lastAttentionAt = Date() }
            session.info.attention = attention
            frame = .status(session.info.statusReport)
        case .status(let status):
            session.info.status = status
            frame = .status(session.info.statusReport)
        case .tags(let tags):
            session.info.tags = tags
            frame = .metadata(TerminalMetadata(tags: tags))
        case .description(let description):
            session.info.description = description
            frame = .metadata(.descriptionChanged(to: description))
        }
        send(frame, to: Array(session.attachments.keys), in: &session)
        sessions[id] = session
        switch annotation {
        case .labels, .tags, .description: saveRecord(id)
        case .attention, .status: break
        }
        changed()
    }

    public func secrets(for id: String) async -> ProcessSecrets? {
        sessions[id]?.secrets
    }

    public func outputTail(_ id: String, maxBytes: Int) async throws -> TerminalOutputTail {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        trimScrollback(&session)
        sessions[id] = session
        let cut = session.scrollback.count > maxBytes
        let tail = Data(session.scrollback.suffix(max(0, maxBytes)))
        return TerminalOutputTail(bytes: cut ? ReplayCut.trimmed(tail) : tail, grid: session.grid,
                                  state: session.info.state, lastOutputAt: session.info.lastOutputAt,
                                  truncated: session.trimmed || session.scrollback.count > maxBytes)
    }

    public func terminate(_ id: String, by client: ClientIdentity) async throws {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running, session.ending == nil, let process = session.process else { return }
        process.signal(SIGHUP)
        session.ending = escalate(process)
        sessions[id] = session
    }

    /// SIGTERM, then SIGKILL, each after the grace period.
    private func escalate(_ process: PTYProcess) -> Task<Void, Never> {
        let grace = configuration.terminateGrace
        return Task {
            for signal in [SIGTERM, SIGKILL] {
                try? await Task.sleep(for: grace)
                if Task.isCancelled { return }
                process.signal(signal)
            }
        }
    }

    public func forget(_ id: String, by client: ClientIdentity) async throws {
        guard let session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state != .running else { throw PTYProviderError.conflict("terminal \(id) is running") }
        sessions[id] = nil
        logger.notice("\(LogText.terminalForgotten(id, evicted: false), privacy: .public)")
        do {
            try configuration.records?.remove(id)
        } catch {
            logger.error("can't drop terminal \(id, privacy: .public)'s record")
        }
        changed()
    }

    public func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        try attach(id, role: role, ifUncontrolled: false, maxObservers: nil, for: client)
    }

    public func attachIfUncontrolled(_ id: String, for client: ClientIdentity) async throws -> any TerminalAttachment {
        try attach(id, role: .controller, ifUncontrolled: true, maxObservers: nil, for: client)
    }

    public func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool, maxObservers: Int,
                       for client: ClientIdentity) async throws -> any TerminalAttachment {
        try attach(id, role: role, ifUncontrolled: ifUncontrolled, maxObservers: Optional(maxObservers), for: client)
    }

    public nonisolated var attachesIfUncontrolled: Bool { true }

    public nonisolated var tracksOutputOffsets: Bool { true }

    public nonisolated var restoresModes: Bool { true }

    public nonisolated var reportsInputProgress: Bool { true }

    public nonisolated var reportsControl: Bool { true }

    public nonisolated var namesControllerStreams: Bool { true }

    public nonisolated var outputKeptBytes: Int? { configuration.scrollbackLimit }

    public nonisolated var keepsTerminalRecords: Bool { configuration.records?.url != nil }

    public func terminalRecords(_ ids: [String]) async -> [String: TerminalRecord] {
        guard let store = configuration.records else { return [:] }
        do {
            try store.prune()
        } catch {
            logger.error("can't prune terminal records")
        }
        return store.records(ids)
    }

    /// At startup, once any hand-off has been adopted: the record of every terminal that was
    /// running and isn't running here now becomes `lost`, ended at `date`. Returns their ids.
    @discardableResult
    public func reconcileRecords(at date: Date) -> [String] {
        guard let store = configuration.records else { return [] }
        let running = Set(sessions.values.filter { $0.info.state == .running }.map(\.info.id))
        do {
            let lost = try store.markLost(except: running, at: date)
            if !lost.isEmpty { logger.notice("\(lost.count, privacy: .public) terminals from before this start are lost") }
            return lost
        } catch {
            logger.error("can't save terminal records")
            return []
        }
    }

    private func recordActivityIfDue(_ id: String) {
        guard configuration.records != nil, let session = sessions[id] else { return }
        let interval = configuration.recordActivityInterval
        func due(_ now: Date?, _ recorded: Date?) -> Bool {
            guard let now else { return false }
            guard let recorded else { return true }
            return now.timeIntervalSince(recorded) >= interval
        }
        guard due(session.info.lastOutputAt, session.recordedOutputAt) || due(session.info.lastInputAt, session.recordedInputAt) else { return }
        saveRecord(id)
    }

    private func saveRecord(_ id: String) {
        guard let store = configuration.records, var session = sessions[id] else { return }
        var record = TerminalRecord(session.info, outputOffset: session.outputOffset)
        record.signal = session.exitSignal
        do {
            try store.save(record)
            session.recordedOutputAt = session.info.lastOutputAt
            session.recordedInputAt = session.info.lastInputAt
            sessions[id] = session
        } catch {
            logger.error("can't save terminal \(id, privacy: .public)'s record")
        }
    }

    public func outputOffset(of id: String) async -> UInt64? {
        sessions[id]?.outputOffset
    }

    private func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool, maxObservers: Int?,
                        for client: ClientIdentity) throws -> any TerminalAttachment {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        try checkHandingOff()
        if ifUncontrolled, session.controller != nil, !client.mayTakeControl(of: session.info) {
            throw PTYProviderError.controlled("terminal \(id) is controlled by another client")
        }
        let full = maxObservers.map { session.info.observerCount >= $0 } ?? false
        if role == .observer, full, let maxObservers { throw PTYProviderError.tooManyObservers(id, max: maxObservers) }
        trimScrollback(&session)
        let key = InputLedger.key(for: client)
        let attachment = ShellAttachment(provider: self, terminal: id, role: role, replay: session.scrollback,
                                         replayEndOffset: session.outputOffset, replayRestore: session.modes.restore,
                                         inputKey: key, inputProgress: role == .controller ? key.map(session.inputLedger.progress) : nil,
                                         grid: session.grid, statusReport: session.info.statusReportIfSet,
                                         limits: configuration.outputLimits)
        if role == .controller {
            if let previous = session.controller, let replaced = session.attachments[previous] {
                if full {
                    session.attachments[previous] = nil
                    replaced.outlet.yield(.error(BelfryCloseReason.displaced))
                    replaced.outlet.finish()
                    logger.notice("terminal \(id, privacy: .public): control taken at the observer limit; the old controller was detached")
                } else {
                    replaced.setRole(.observer)
                    send(.role(.observer), to: [previous], in: &session)
                }
            }
            Self.closePaste(&session)
            session.controller = attachment.id
            session.info.controller = client.deviceName
            session.info.controlledBy = client.creator
            session.info.controllerStream = client.controllerStream
            session.info.lastControlledAt = nil
            announceControl(in: &session)
        }
        session.attachments[attachment.id] = attachment
        Self.updateCounts(&session)
        tellWatchers()
        if session.ticker == nil { session.ticker = tick(id) }
        sessions[id] = session
        return attachment
    }

    // MARK: - Hand-off

    /// Why streams end and creates are refused while the host hands off to its next image.
    public static let restartingReason = "server restarting"

    /// Everything a new image of the host needs to carry on serving this provider's terminals,
    /// including their secrets and scrollback: it must only ever travel in an unlinked file.
    public struct HandoffState: Codable, Sendable {
        public struct Terminal: Codable, Sendable {
            public var info: TerminalInfo
            /// The PTY master, kept open across exec; nil once the process has ended.
            public var masterFD: Int32?
            public var secrets: ProcessSecrets
            public var clientMetadata: String?
            public var scrollback: Data
            public var trimmed: Bool
            /// `Session.outputOffset`; nil from an image that predates it (issue 0086), which
            /// then counts from the scrollback it handed off.
            public var outputOffset: UInt64?
            public var grid: TerminalGrid
            public var endedOrder: Int?
            /// It was being ended (SIGHUP sent, SIGTERM and SIGKILL to follow).
            public var terminating: Bool
            /// When it exited and the signal that ended it; nil from images before issue 0097.
            public var endedAt: Date?
            public var signal: Int32?
            /// Input queued and not yet written to the PTY, in order; the next image writes it
            /// first (issue 0191). Nil from older images, and when there is none.
            public var unwrittenInput: Data? = nil
            /// `CreateTerminalRequest.input` not typed yet (issue 0185); the next image types it
            /// as the first image would have (issue 0242), its wait for bracketed paste started anew.
            public var typedInput: Data? = nil
            /// The shell had turned bracketed paste on (issue 0242): the rest of `typedInput` goes a
            /// line per prompt with no fallback. Nil from older images, and when false.
            public var typedInputPasting: Bool? = nil
            /// The modes as of `scrollback`'s first byte (issue 0192). Nil from older images,
            /// which then restore none.
            public var modes: TerminalModes? = nil
            /// Each client's `sequencedInput` progress, by `InputLedger.key` (issue 0192).
            public var inputProgress: [String: InputProgress]? = nil
            /// The `sequencedInput` frames in `unwrittenInput`, each with the offset just past
            /// its last byte, so the next image counts them written when it writes them.
            public var unwrittenMarks: [UnwrittenMark]? = nil
        }

        public struct UnwrittenMark: Codable, Sendable, Equatable {
            public var client: String
            public var seq: UInt64
            public var end: Int

            public init(client: String, seq: UInt64, end: Int) {
                self.client = client
                self.seq = seq
                self.end = end
            }
        }

        public var exits: Int
        public var terminals: [Terminal]

        /// The running terminals' pids and masters: what a new image needs even if it can't read
        /// the rest.
        public var orphans: [HandoffOrphan] {
            terminals.compactMap { terminal in
                guard terminal.info.state == .running, let fd = terminal.masterFD, let pid = terminal.info.pid else { return nil }
                return HandoffOrphan(pid: pid, masterFD: fd)
            }
        }
    }

    public struct HandoffAdoption: Sendable, Equatable {
        /// Running terminals now served by this image.
        public var running: [String] = []
        /// Records of ended terminals, including any that ended during the hand-off.
        public var ended: [String] = []
        /// Terminals that couldn't be adopted, and why; their PTYs are closed.
        public var failed: [String] = []

        public init(running: [String] = [], ended: [String] = [], failed: [String] = []) {
            self.running = running
            self.ended = ended
            self.failed = failed
        }
    }

    /// Stops reading every PTY (unread output stays in the kernel), ends every stream with
    /// `restartingReason`, refuses creates and attaches, and returns the state to hand off. The
    /// masters stay open; `cancelHandoff()` undoes it all but the ended streams.
    public func prepareHandoff() async -> HandoffState {
        handingOff = true
        quiet.removeAll()
        let running = sessions.values.compactMap { session -> (String, PTYProcess)? in
            guard session.info.state == .running, let process = session.process else { return nil }
            return (session.info.id, process)
        }
        for (_, process) in running { process.pause() }
        for (id, _) in running where !quiet.contains(id) {
            await withCheckedContinuation { quietWaiters[id] = $0 }
        }
        for id in Array(sessions.keys) {
            guard var session = sessions[id] else { continue }
            for attachment in session.attachments.values {
                attachment.outlet.yield(.error(Self.restartingReason))
                attachment.outlet.finish()
                endingStreams.insert(attachment.id)
            }
            session.attachments = [:]
            Self.releaseControl(&session)
            Self.updateCounts(&session)
            session.stopSampling()
            trimScrollback(&session)
            session.inputFallback?.cancel()
            session.inputFallback = nil
            sessions[id] = session
        }
        var terminals: [HandoffState.Terminal] = []
        let caps = Self.handoffCaps(sessions.mapValues(\.scrollback.count), ended: endedOldestFirst(),
                                    endedBytes: configuration.endedRetention.scrollbackBytes,
                                    budget: configuration.handoffScrollbackBudget)
        for live in sessions.values.sorted(by: { $0.info.createdAt < $1.info.createdAt }) {
            // Only the state is cut to the budget: if the hand-off doesn't happen, nothing is lost.
            var session = live
            if let cap = caps[session.info.id] { Self.keepNewest(cap, of: &session) }
            let running = session.info.state == .running
            var terminal = HandoffState.Terminal(info: session.info, masterFD: running ? session.process?.masterDescriptor : nil,
                                                 secrets: session.secrets, clientMetadata: session.clientMetadata,
                                                 scrollback: session.scrollback, trimmed: session.trimmed,
                                                 outputOffset: session.outputOffset, grid: session.grid,
                                                 endedOrder: session.endedOrder, terminating: running && session.ending != nil,
                                                 endedAt: session.info.endedAt, signal: session.exitSignal)
            terminal.modes = session.modes
            let progress = session.inputLedger.all
            terminal.inputProgress = progress.isEmpty ? nil : progress
            if running, let process = session.process {
                let unwritten = await process.unwrittenInput()
                terminal.unwrittenInput = unwritten.bytes.isEmpty ? nil : unwritten.bytes
                let marks = unwritten.marks.map { HandoffState.UnwrittenMark(client: $0.mark.client, seq: $0.mark.seq, end: $0.end) }
                terminal.unwrittenMarks = marks.isEmpty ? nil : marks
                terminal.typedInput = session.pendingInput
                terminal.typedInputPasting = session.pendingInput != nil && session.inputPasting ? true : nil
            }
            terminals.append(terminal)
        }
        // The next image reads the same records file; bring running terminals' offsets up to date.
        for terminal in terminals where terminal.info.state == .running { saveRecord(terminal.info.id) }
        return HandoffState(exits: exits, terminals: terminals)
    }

    /// After `prepareHandoff()`: waits, up to `limit`, for every stream it ended to be detached,
    /// which a server does once it has sent the stream's last frame and started the close. Until
    /// then the `restartingReason` frame may still sit in the stream, and a server shutting down
    /// would close the connection without it. Returns how many streams were still open.
    public func waitForEndedStreams(upTo limit: Duration) async -> Int {
        guard !endingStreams.isEmpty else { return 0 }
        let timeout = Task { [weak self] in
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            await self?.stopWaitingForEndedStreams()
        }
        await withCheckedContinuation { endingStreamsWaiter = $0 }
        timeout.cancel()
        let open = endingStreams.count
        endingStreams.removeAll()
        return open
    }

    private func stopWaitingForEndedStreams() {
        endingStreamsWaiter?.resume()
        endingStreamsWaiter = nil
    }

    /// After a hand-off that didn't happen: reads the PTYs again and lets clients back in.
    public func cancelHandoff() {
        handingOff = false
        endingStreams.removeAll()
        for session in sessions.values where session.info.state == .running {
            session.process?.resume()
            if session.pendingInput != nil { armTypedInput(session.info.id) }
        }
    }

    /// Serves the terminals of a previous image of this process. A terminal that can't be
    /// adopted is logged, its master closed and its record kept as ended (code 129, as for the
    /// SIGHUP its shell gets); the rest are adopted regardless. `children` false: the shells were
    /// a dead host's, taken back from its hand-off keeper (issue 0237), so they are watched as
    /// non-children (`PTYProcess.init(adoptingNonChild:pid:)`).
    public func adopt(_ state: HandoffState, children: Bool = true) -> HandoffAdoption {
        var report = HandoffAdoption()
        exits = max(exits, state.exits)
        for terminal in state.terminals {
            var info = terminal.info
            info.controller = nil
            info.controlledBy = nil
            info.controllerStream = nil
            info.observerCount = 0
            guard sessions[info.id] == nil else {
                if let fd = terminal.masterFD { close(fd) }
                report.failed.append("\(info.id): already exists")
                continue
            }
            var process: PTYProcess?
            var endedOrder = terminal.endedOrder
            let kept = configuration.records?.record(info.id)
            var endedAt = terminal.endedAt ?? kept?.endedAt
            if info.state == .running {
                do {
                    guard let fd = terminal.masterFD, let pid = info.pid else { throw PTYProcess.AdoptError.badMaster }
                    do {
                        process = try Self.adoptProcess(master: fd, pid: pid, children: children)
                    } catch {
                        close(fd)
                        throw error
                    }
                } catch {
                    logger.error("can't adopt terminal \(info.id, privacy: .public) (pid \(info.pid ?? 0, privacy: .public)): \(String(describing: error), privacy: .public); its PTY is closed")
                    report.failed.append("\(info.id): \(error)")
                    info.state = .exited(code: 129)
                    exits += 1
                    endedOrder = exits
                    endedAt = Date()
                }
            }
            var session = Session(info: info, process: process, secrets: terminal.secrets,
                                  clientMetadata: terminal.clientMetadata, grid: terminal.grid)
            session.scrollback = terminal.scrollback
            session.trimmed = terminal.trimmed
            session.modes = terminal.modes ?? TerminalModes()
            session.inputLedger = InputLedger(terminal.inputProgress ?? [:])
            session.outputOffset = terminal.outputOffset ?? UInt64(terminal.scrollback.count)
            session.endedOrder = endedOrder
            session.info.endedAt = info.state == .running ? nil : (endedAt ?? Date())
            session.exitSignal = terminal.signal ?? kept?.signal
            start(session)
            if let process {
                if let unwritten = terminal.unwrittenInput, !unwritten.isEmpty {
                    Self.write(unwritten, marks: terminal.unwrittenMarks ?? [], to: process, ledger: session.inputLedger)
                }
                if let typed = terminal.typedInput, !typed.isEmpty {
                    sessions[info.id]?.pendingInput = typed
                    sessions[info.id]?.inputPasting = terminal.typedInputPasting ?? false
                    armTypedInput(info.id)
                }
                if terminal.terminating { sessions[info.id]?.ending = escalate(process) }
                report.running.append(info.id)
            } else if info.state != .running {
                report.ended.append(info.id)
            }
        }
        logger.notice("adopted \(report.running.count, privacy: .public) running and \(report.ended.count, privacy: .public) ended terminals from a hand-off; \(report.failed.count, privacy: .public) failed")
        return report
    }

    /// When a hand-off's state can't be read: serves each inherited PTY as a new interactive
    /// terminal (new id and secrets, no scrollback), so no shell is lost.
    public func adoptOrphans(_ orphans: [HandoffOrphan], children: Bool = true) -> HandoffAdoption {
        var report = HandoffAdoption()
        for orphan in orphans {
            let id = "pid\(orphan.pid)"
            let process: PTYProcess
            do {
                guard sessions[id] == nil else { throw PTYProcess.AdoptError.badMaster }
                process = try Self.adoptProcess(master: orphan.masterFD, pid: orphan.pid, children: children)
            } catch {
                close(orphan.masterFD)
                logger.error("can't adopt pid \(orphan.pid, privacy: .public): \(String(describing: error), privacy: .public); its PTY is closed")
                report.failed.append("\(id): \(error)")
                continue
            }
            var size = winsize()
            let grid = ioctl(orphan.masterFD, UInt(TIOCGWINSZ), &size) == 0 && size.ws_col > 0 && size.ws_row > 0
                ? TerminalGrid(columns: size.ws_col, rows: size.ws_row, pixelWidth: size.ws_xpixel, pixelHeight: size.ws_ypixel)
                : TerminalGrid(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0)
            let info = TerminalInfo(id: id, title: "restored shell", pid: orphan.pid, createdAt: Date(),
                                    columns: Int(grid.columns), rows: Int(grid.rows), pixelWidth: Int(grid.pixelWidth),
                                    pixelHeight: Int(grid.pixelHeight), foregroundPid: orphan.pid)
            start(Session(info: info, process: process, secrets: ProcessSecrets.generate(), grid: grid))
            report.running.append(id)
        }
        logger.notice("adopted \(report.running.count, privacy: .public) terminals without their state; \(report.failed.count, privacy: .public) failed")
        return report
    }

    /// A shell this image inherited: its child, or, when it isn't (`children` false, or a shell an
    /// earlier image of this process took back from a keeper, issue 0237), a non-child.
    private static func adoptProcess(master: Int32, pid: Int32, children: Bool) throws(PTYProcess.AdoptError) -> PTYProcess {
        if children {
            do {
                return try PTYProcess(adopting: master, pid: pid)
            } catch .notAChild {
            } catch {
                throw error
            }
        }
        return try PTYProcess(adoptingNonChild: master, pid: pid)
    }

    /// Running terminals whose shell isn't this process's child (taken back from a keeper, issue
    /// 0237): only a build that lists `Handoff.adoptsNonChildrenFeature` can adopt them.
    public func runningNonChildren() -> Int {
        sessions.values.count { $0.info.state == .running && $0.process?.isChild == false }
    }

    /// Calls `onChange` with every terminal, as after a change.
    public func republish() {
        changed()
    }

    private func quiesced(_ id: String) {
        quiet.insert(id)
        quietWaiters.removeValue(forKey: id)?.resume()
    }

    // MARK: - Internal

    func receive(_ frame: StreamFrame, from attachment: UUID, terminal id: String) {
        guard var session = sessions[id], session.info.state == .running else { return }
        guard session.controller == attachment else {
            // Demoted after the server checked its role (issue 0211): refused as `StreamGate` does.
            if frame.requiresController {
                session.attachments[attachment]?.outlet.yield(.error("observers can't send input or resize"))
            }
            return
        }
        switch frame {
        case .input(let bytes):
            let outcome = session.inputGate.admit(bytes, waiting: session.process?.unwrittenCount ?? 0)
            if !outcome.write.isEmpty { session.process?.write(outcome.write) }
            if let refusal = refusal(outcome, seq: nil) { session.attachments[attachment]?.outlet.yield(.error(refusal)) }
            session.info.lastInputAt = Date()
            sessions[id] = session
            recordActivityIfDue(id)
        case .sequencedInput(let seq, let bytes):
            guard let sender = session.attachments[attachment] else { return }
            let outlet = sender.outlet
            let outcome = session.inputGate.admit(bytes, waiting: session.process?.unwrittenCount ?? 0)
            if outcome.refusedAny {
                if !outcome.write.isEmpty { session.process?.write(outcome.write) }
                if let refusal = refusal(outcome, seq: seq) { outlet.yield(.error(refusal)) }
            } else if let key = sender.inputKey {
                let ledger = session.inputLedger
                ledger.accepted(seq, by: key)
                session.process?.write(outcome.write, mark: PTYProcess.InputMark(client: key, seq: seq)) {
                    ledger.written(seq, by: key)
                    outlet.yield(.inputAck(seq: seq))
                }
            } else {
                session.process?.write(outcome.write) { outlet.yield(.inputAck(seq: seq)) }
            }
            session.info.lastInputAt = Date()
            sessions[id] = session
            recordActivityIfDue(id)
        case .closeInput:
            session.attachments[attachment]?.outlet.yield(.error("closeInput applies only to pipe processes"))
        case .resize(let grid):
            guard grid.columns > 0, grid.rows > 0 else { return }
            session.process?.resize(grid)
            session.grid = grid
            session.info.columns = Int(grid.columns)
            session.info.rows = Int(grid.rows)
            session.info.pixelWidth = Int(grid.pixelWidth)
            session.info.pixelHeight = Int(grid.pixelHeight)
            send(.geometry(grid), to: Array(session.attachments.keys), in: &session)
            sessions[id] = session
            tellWatchers()
        default:
            return
        }
    }

    /// The `error` frame's text for input the gate refused; nil when nothing was, or for plain
    /// `input` when only more of an already reported paste was dropped. With `seq`, it names the
    /// `sequencedInput` that gets no `inputAck`.
    private func refusal(_ outcome: InputGate.Outcome, seq: UInt64?) -> String? {
        let limit = Self.size(configuration.inputLimit)
        var text: String
        if outcome.refusedPaste {
            text = "paste refused: the terminal has too much input waiting to take a paste of up to "
                + "\(Self.size(configuration.maxPasteBytes)) (limit \(limit)); none of the paste is written"
        } else if outcome.refusedInput {
            text = "input refused: the terminal has too much input waiting (limit \(limit)); this frame's input is not written"
        } else if outcome.droppedPaste, seq != nil {
            text = "paste refused: this frame is part of a refused paste and is not written"
        } else {
            return nil
        }
        if let seq { text += " (seq \(seq))" }
        return text
    }

    private static func size(_ bytes: Int) -> String {
        bytes > 0 && bytes % (1 << 20) == 0 ? "\(bytes >> 20) MiB" : "\(bytes) bytes"
    }

    func detach(_ attachment: UUID, terminal id: String) {
        if endingStreams.remove(attachment) != nil, endingStreams.isEmpty { stopWaitingForEndedStreams() }
        guard var session = sessions[id], let removed = session.attachments.removeValue(forKey: attachment) else { return }
        removed.outlet.finish()
        let wasController = session.controller == attachment
        if wasController { Self.releaseControl(&session) }
        Self.updateCounts(&session)
        tellWatchers()
        if wasController { announceControl(in: &session) }
        if session.attachments.isEmpty {
            session.ticker?.cancel()
            session.ticker = nil
        }
        sessions[id] = session
        if wasController { saveRecord(id) }
    }

    private func handle(_ event: PTYProcess.Event, terminal id: String) {
        if case .paused = event { return quiesced(id) }
        // Taken out, so appending doesn't copy the scrollback the dictionary still shares.
        guard var session = sessions.removeValue(forKey: id) else { return }
        var notify = false
        switch event {
        case .output(let bytes):
            session.scrollback.append(bytes)
            session.outputOffset += UInt64(bytes.count)
            if session.scrollback.count > configuration.scrollbackLimit + configuration.scrollbackLimit / 4 {
                trimScrollback(&session)
            }
            session.info.lastOutputAt = Date()
            session.outputAt = configuration.processSampling.clock.now
            if session.quietWait == nil, !handingOff { session.quietWait = waitForQuiet(id) }
            send(.output(bytes), to: Array(session.attachments.keys), in: &session)
            followTypedInput(bytes, in: &session)
            if let title = TitleScanner.lastTitle(in: bytes), title != session.info.title {
                session.info.title = title
                send(.metadata(TerminalMetadata(title: title)), to: Array(session.attachments.keys), in: &session)
                notify = true
            }
        case .exited(let code, let signal):
            session.info.endedAt = Date()
            session.exitSignal = signal
            session.ending?.cancel()
            session.ending = nil
            session.stopSampling()
            session.info.state = .exited(code: code)
            Self.dropTypedInput(&session)
            let runtime = UInt64(max(0, Date().timeIntervalSince(session.info.createdAt)) * 1000)
            for attachment in session.attachments.values {
                attachment.outlet.yield(.exited(code: code, runtimeMilliseconds: runtime))
                attachment.outlet.finish()
            }
            session.attachments = [:]
            Self.releaseControl(&session)
            Self.updateCounts(&session)
            trimScrollback(&session)
            exits += 1
            session.endedOrder = exits
            logger.notice("\(LogText.terminalExited(id, code: code, seconds: Int(runtime / 1000)), privacy: .public)")
            notify = true
        case .paused:
            break
        }
        sessions[id] = session
        if case .exited = event {
            saveRecord(id)
            evictEnded()
        } else {
            recordActivityIfDue(id)
        }
        if notify { changed() }
    }

    /// Cuts the scrollback to `scrollbackLimit`, at a safe start. Output may run a quarter over
    /// the limit between cuts, so a cut costs once per quarter of the limit rather than per
    /// chunk (issue 0210); everything that reads the scrollback cuts it first.
    private func trimScrollback(_ session: inout Session) {
        Self.keepNewest(configuration.scrollbackLimit, of: &session)
    }

    /// Cuts the scrollback to its newest `limit` bytes, less a partial sequence or line at their
    /// front (`ReplayCut`), following the modes through what is dropped.
    private static func keepNewest(_ limit: Int, of session: inout Session) {
        let excess = session.scrollback.count - max(0, limit)
        guard excess > 0 else { return }
        let drop = excess + ReplayCut.dropCount(session.scrollback.suffix(max(0, limit)))
        session.modes.feed(session.scrollback.prefix(drop))
        session.scrollback = Data(session.scrollback.dropFirst(drop))
        session.trimmed = true
    }

    /// `handoffCaps(_:budget:)`, after first cutting the `ended` terminals (oldest first) to
    /// `endedBytes` until the total fits (issue 0241): a running terminal's output is worth more.
    static func handoffCaps(_ sizes: [String: Int], ended: [String], endedBytes: Int, budget: Int) -> [String: Int] {
        var sizes = sizes
        var total = sizes.values.reduce(0, +)
        var caps: [String: Int] = [:]
        let floor = max(0, endedBytes)
        for id in ended where total > budget {
            guard let size = sizes[id], size > floor else { continue }
            caps[id] = floor
            sizes[id] = floor
            total -= size - floor
        }
        return caps.merging(handoffCaps(sizes, budget: budget)) { min($0, $1) }
    }

    /// The cap for each scrollback in `sizes` that a hand-off must cut so they total at most
    /// `budget`: the smaller ones are kept whole and the rest share what is left equally.
    static func handoffCaps(_ sizes: [String: Int], budget: Int) -> [String: Int] {
        guard sizes.values.reduce(0, +) > budget else { return [:] }
        let sorted = sizes.sorted { $0.value < $1.value }
        var left = max(0, budget)
        for (index, entry) in sorted.enumerated() {
            let share = left / (sorted.count - index)
            guard entry.value <= share else {
                return Dictionary(uniqueKeysWithValues: sorted[index...].map { ($0.key, share) })
            }
            left -= entry.value
        }
        return [:]
    }

    /// Writes input a hand-off carried, counting each `sequencedInput` frame in it written once
    /// its last byte is.
    private static func write(_ unwritten: Data, marks: [HandoffState.UnwrittenMark], to process: PTYProcess,
                              ledger: InputLedger) {
        var start = 0
        for mark in marks where mark.end >= start && mark.end <= unwritten.count {
            ledger.accepted(mark.seq, by: mark.client)
            process.write(Data(unwritten.dropFirst(start).prefix(mark.end - start))) { ledger.written(mark.seq, by: mark.client) }
            start = mark.end
        }
        if start < unwritten.count { process.write(Data(unwritten.dropFirst(start))) }
    }

    // MARK: - Foreground process sampling

    /// Samples once `quietDelay` has passed with no output; one task per burst, not per chunk.
    private func waitForQuiet(_ id: String) -> Task<Void, Never> {
        let sampling = configuration.processSampling
        return Task {
            while let outputAt = sessions[id]?.outputAt {
                do {
                    try await sampling.clock.sleep(until: outputAt + sampling.quietDelay)
                } catch {
                    return
                }
                guard sessions[id]?.outputAt == outputAt else { continue }
                sessions[id]?.outputAt = nil
            }
            sessions[id]?.quietWait = nil
            await sample(id)
        }
    }

    /// Samples every `interval` until the last client detaches or the terminal ends.
    private func tick(_ id: String) -> Task<Void, Never> {
        let sampling = configuration.processSampling
        return Task {
            while true {
                do {
                    try await sampling.clock.sleep(until: sampling.clock.now + sampling.interval)
                } catch {
                    return
                }
                guard let session = sessions[id], session.info.state == .running, !session.attachments.isEmpty else {
                    if !Task.isCancelled { sessions[id]?.ticker = nil }
                    return
                }
                await sample(id)
            }
        }
    }

    /// Reads the foreground process group now, updating the terminal and its clients as a
    /// regular sample does.
    public func foregroundPid(of id: String) async -> Int32? {
        await sample(id)?.foregroundPid
    }

    /// Reads the foreground process and folder, and sends what changed in a `metadata` frame.
    @discardableResult
    private func sample(_ id: String) async -> TerminalProcessSample? {
        guard !handingOff, let process = sessions[id]?.process, sessions[id]?.info.state == .running else { return nil }
        guard let sample = await process.sample(with: configuration.processSampling.sampler) else { return nil }
        guard !handingOff, var session = sessions[id], session.info.state == .running else { return nil }
        var change = TerminalMetadata()
        if let pid = sample.foregroundPid, pid != session.info.foregroundPid {
            session.info.foregroundPid = pid
            change.foregroundPid = pid
        }
        if let directory = sample.workingDirectory, directory != session.info.workingDirectory {
            session.info.workingDirectory = directory
            change.workingDirectory = directory
        }
        guard change != TerminalMetadata() else { return sample }
        send(.metadata(change), to: Array(session.attachments.keys), in: &session)
        sessions[id] = session
        changed()
        return sample
    }

    /// Brings ended terminals within `endedRetention`: cuts the oldest ones' output, then forgets
    /// the oldest.
    private func evictEnded() {
        let retention = configuration.endedRetention
        let cuts = retention.cuts(endedOldestFirst().map { (id: $0, bytes: sessions[$0]?.scrollback.count ?? 0) })
        for id in cuts.trims {
            guard var session = sessions.removeValue(forKey: id) else { continue }
            Self.keepNewest(retention.scrollbackBytes, of: &session)
            sessions[id] = session
        }
        for id in cuts.evictions {
            sessions[id] = nil
            logger.notice("\(LogText.terminalForgotten(id, evicted: true), privacy: .public)")
        }
    }

    private func endedOldestFirst() -> [String] {
        sessions.values.compactMap { session in session.endedOrder.map { (session.info.id, $0) } }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }

    private func changed() {
        tellWatchers()
        guard let onChange = configuration.onChange else { return }
        onChange(sessions.values.map(\.info).sorted { $0.createdAt < $1.createdAt })
    }

    /// Delivers a frame; an attachment whose client fell behind is cut off and dropped.
    private func send(_ frame: StreamFrame, to ids: [UUID], in session: inout Session) {
        var released = false
        for id in ids {
            guard let attachment = session.attachments[id], attachment.outlet.yield(frame) == .overflowed else { continue }
            session.attachments[id] = nil
            if session.controller == id {
                Self.releaseControl(&session)
                released = true
            }
            Self.updateCounts(&session)
            tellWatchers()
            let terminal = session.info.id
            logger.notice("dropped an attachment to \(terminal, privacy: .public): its client fell behind")
        }
        if released { announceControl(in: &session) }
    }

    /// Tells every attached stream who controls the terminal now (issue 0194). A new controller
    /// isn't attached yet when this runs, so only the others hear of it.
    private func announceControl(in session: inout Session) {
        tellWatchers()
        let control = TerminalControl(controller: session.info.controller, controlledBy: session.info.controlledBy,
                                      controllerStream: session.info.controllerStream)
        send(.control(control), to: Array(session.attachments.keys), in: &session)
    }

    /// Drops the controller, if any, closing a paste it left open, and stamps `lastControlledAt`
    /// (issue 0111).
    private static func releaseControl(_ session: inout Session) {
        closePaste(&session)
        guard session.controller != nil else { return }
        session.controller = nil
        session.info.controller = nil
        if let controller = session.info.controlledBy {
            session.info.lastControlledBy = controller
            session.info.lastControllerStream = session.info.controllerStream
        }
        session.info.controlledBy = nil
        session.info.controllerStream = nil
        session.info.lastControlledAt = Date()
    }

    /// The controller's input ends here: an open paste is closed with `ESC[201~`, queued before
    /// any other client's input (issue 0191).
    private static func closePaste(_ session: inout Session) {
        let close = session.inputGate.controllerChanged()
        if !close.isEmpty { session.process?.write(close) }
    }

    private static func updateCounts(_ session: inout Session) {
        session.info.observerCount = session.attachments.count - (session.controller == nil ? 0 : 1)
    }

    private static func makeID() -> String {
        String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    }

    private static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count)
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
    }

    /// `program` when it has a slash (relative to `directory`), else the first executable of
    /// that name on `path`.
    static func resolve(_ program: String, path: String?, in directory: String) -> String? {
        if program.contains("/") {
            let full = program.hasPrefix("/") ? program : "\(directory)/\(program)"
            return FileManager.default.isExecutableFile(atPath: full) ? full : nil
        }
        for folder in (path ?? "/usr/bin:/bin").split(separator: ":") where !folder.isEmpty {
            let candidate = "\(folder)/\(program)"
            if FileManager.default.isExecutableFile(atPath: candidate), !isDirectory(candidate) { return candidate }
        }
        return nil
    }

    private static func clamp(_ value: Int, default fallback: UInt16, max limit: UInt16 = .max) -> UInt16 {
        value > 0 ? UInt16(min(value, Int(limit))) : fallback
    }

    /// The request's folder, with a leading `~` meaning this host's home: a client can't know
    /// the remote home, so it sends `~/...`.
    static func workingDirectory(_ requested: String?, home: String) -> String {
        guard let requested, !requested.isEmpty, requested != "~" else { return home }
        guard requested.hasPrefix("~/") else { return requested }
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        return base + requested.dropFirst()
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Nil when `directory` can be the start folder, else why not (issue 0198).
    private static func startFolderProblem(_ directory: String) -> String? {
        guard isDirectory(directory) else { return "working directory not found" }
        guard access(directory, X_OK) == 0 else { return "working directory can't be entered" }
        return nil
    }
}

/// A child and its PTY master inherited across an exec hand-off.
public struct HandoffOrphan: Sendable, Equatable {
    public var pid: Int32
    public var masterFD: Int32

    public init(pid: Int32, masterFD: Int32) {
        self.pid = pid
        self.masterFD = masterFD
    }
}

final class ShellAttachment: TerminalAttachment, @unchecked Sendable {
    let id = UUID()
    let provider: ShellProvider
    let terminal: String
    let replay: Data
    let replayEndOffset: UInt64?
    let replayRestore: Data
    /// `InputLedger.key` of the client that attached.
    let inputKey: String?
    let inputProgress: InputProgress?
    let grid: TerminalGrid
    let statusReport: TerminalStatusReport?
    let outlet: FrameOutlet
    private let lock = NSLock()
    private var currentRole: TerminalRole

    init(provider: ShellProvider, terminal: String, role: TerminalRole, replay: Data, replayEndOffset: UInt64,
         replayRestore: Data, inputKey: String?, inputProgress: InputProgress?,
         grid: TerminalGrid, statusReport: TerminalStatusReport?, limits: FrameOutlet.Limits) {
        self.provider = provider
        self.terminal = terminal
        self.currentRole = role
        self.replay = replay
        self.replayEndOffset = replayEndOffset
        self.replayRestore = replayRestore
        self.inputKey = inputKey
        self.inputProgress = inputProgress
        self.grid = grid
        self.statusReport = statusReport
        self.outlet = FrameOutlet(limits: limits)
    }

    var frames: AsyncStream<StreamFrame> { outlet.frames }

    var role: TerminalRole { lock.withLock { currentRole } }

    func setRole(_ role: TerminalRole) { lock.withLock { currentRole = role } }

    func receive(_ frame: StreamFrame) async {
        await provider.receive(frame, from: id, terminal: terminal)
    }

    func detach() async {
        await provider.detach(id, terminal: terminal)
    }
}

/// Finds the window title a program set with OSC 0 or OSC 2 in one chunk of output. A sequence
/// split across chunks is missed; the next title change catches up.
enum TitleScanner {
    static func lastTitle(in bytes: Data) -> String? {
        let data = [UInt8](bytes)
        var title: String?
        var index = 0
        while index + 3 < data.count {
            guard data[index] == 0x1b, data[index + 1] == 0x5d,
                  data[index + 2] == 0x30 || data[index + 2] == 0x32, data[index + 3] == 0x3b else {
                index += 1
                continue
            }
            let start = index + 4
            var end = start
            while end < data.count, data[end] != 0x07, !(data[end] == 0x1b && end + 1 < data.count && data[end + 1] == 0x5c) {
                end += 1
            }
            guard end < data.count else { break }
            title = String(decoding: data[start..<end], as: UTF8.self)
            index = end + 1
        }
        return title
    }
}
