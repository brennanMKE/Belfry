// ShellProvider.swift

import BelfryProtocol
import BelfryServer
import Darwin
import Foundation
import os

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
        /// Called with every terminal when one starts, exits, is forgotten, changes its title or is annotated.
        /// Runs on the provider's actor, so calls arrive in order; keep it quick.
        public var onChange: (@Sendable ([TerminalInfo]) -> Void)?

        public init(shell: String, loginShell: Bool, environment: [String: String], homeDirectory: String,
                    scrollbackLimit: Int = 1 << 20, terminateGrace: Duration = .seconds(2),
                    outputLimits: FrameOutlet.Limits = FrameOutlet.Limits(), maxTerminals: Int = 128,
                    endedRetention: EndedTerminalRetention = EndedTerminalRetention(),
                    onChange: (@Sendable ([TerminalInfo]) -> Void)? = nil) {
            self.shell = shell
            self.loginShell = loginShell
            self.environment = environment
            self.homeDirectory = homeDirectory
            self.scrollbackLimit = scrollbackLimit
            self.terminateGrace = terminateGrace
            self.outputLimits = outputLimits
            self.maxTerminals = maxTerminals
            self.endedRetention = endedRetention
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
                "LANG": process["LANG"] ?? "en_US.UTF-8",
            ]
            if let tmp = process["TMPDIR"] { environment["TMPDIR"] = tmp }
            return Configuration(shell: shell, loginShell: true, environment: environment, homeDirectory: home)
        }
    }

    private struct Session {
        var info: TerminalInfo
        let process: PTYProcess
        let secrets: ProcessSecrets
        var clientMetadata: String?
        var scrollback = Data()
        /// Output was dropped from the front of `scrollback`.
        var trimmed = false
        var attachments: [UUID: ShellAttachment] = [:]
        var controller: UUID?
        var grid: TerminalGrid
        var ending: Task<Void, Never>?
        /// Order of exit, for evicting the oldest ended first.
        var endedOrder: Int?
    }

    private let configuration: Configuration
    private var sessions: [String: Session] = [:]
    private var exits = 0
    private var logger: Logger { BelfryLogging.logger("ShellProvider") }

    public init(configuration: Configuration = .currentUser()) {
        self.configuration = configuration
    }

    public func terminals() async -> [TerminalInfo] {
        sessions.values.map(\.info).sorted { $0.createdAt < $1.createdAt }
    }

    public func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        guard request.kind == .terminal else {
            throw PTYProviderError.conflict("this server can't host \(request.kind.rawValue) processes")
        }
        try checkCapacity()
        let id = Self.makeID()
        let grid = TerminalGrid(columns: Self.clamp(request.columns, default: 80), rows: Self.clamp(request.rows, default: 24),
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
        var environment = configuration.environment
        environment[BelfryEnvironment.terminalID] = id
        for scope in Set(request.exportSecrets) {
            environment[BelfryEnvironment.name(for: scope)] = secrets.secret(scope).value
        }
        let directory = request.workingDirectory ?? configuration.homeDirectory
        guard Self.isDirectory(directory) else {
            throw PTYProviderError.invalidRequest("working directory not found")
        }
        let process = try spawn(configuration.shell, arguments, environment, directory, grid)
        let info = TerminalInfo(id: id, title: request.command ?? shellName, workingDirectory: directory,
                                command: request.command ?? shellName, pid: process.pid, createdAt: Date(),
                                columns: Int(grid.columns), rows: Int(grid.rows), pixelWidth: Int(grid.pixelWidth),
                                pixelHeight: Int(grid.pixelHeight), creator: client.creator, labels: request.labels,
                                kind: request.kind, controllerPolicy: request.controllerPolicy,
                                purpose: request.purpose ?? .interactive)
        start(Session(info: info, process: process, secrets: secrets, grid: grid))
        logger.notice("\(LogText.terminalCreated(info), privacy: .public)")
        return CreatedTerminal(terminal: info, secrets: secrets)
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
        let id = session.info.id
        let process = session.process
        sessions[id] = session
        changed()
        Task { [process] in
            for await event in process.events { self.handle(event, terminal: id) }
        }
    }

    /// Runs `request.arguments` as given, with exactly `request.environment` plus the
    /// `BelfryEnvironment` names. `argv[0]` without a slash is looked up on that environment's
    /// `PATH`. Never logs argv or env.
    public func createLocal(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        guard request.kind == .terminal else {
            throw PTYProviderError.conflict("this server can't host \(request.kind.rawValue) processes")
        }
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
        let grid = TerminalGrid(columns: Self.clamp(request.columns, default: 80), rows: Self.clamp(request.rows, default: 24),
                                pixelWidth: Self.clamp(request.pixelWidth, default: 0),
                                pixelHeight: Self.clamp(request.pixelHeight, default: 0))
        let secrets = ProcessSecrets.generate()
        var environment = request.environment
        environment[BelfryEnvironment.terminalID] = id
        for scope in Set(request.exportSecrets) {
            environment[BelfryEnvironment.name(for: scope)] = secrets.secret(scope).value
        }
        let directory = request.workingDirectory ?? configuration.homeDirectory
        guard Self.isDirectory(directory) else {
            throw PTYProviderError.invalidRequest("working directory not found")
        }
        guard let program = Self.resolve(request.arguments[0], path: request.environment["PATH"], in: directory) else {
            throw PTYProviderError.invalidRequest("program not found")
        }
        let process = try spawn(program, request.arguments, environment, directory, grid)
        let display = request.displayName ?? (request.arguments[0] as NSString).lastPathComponent
        let info = TerminalInfo(id: id, title: display, workingDirectory: directory, command: display, pid: process.pid,
                                createdAt: Date(), columns: Int(grid.columns), rows: Int(grid.rows),
                                pixelWidth: Int(grid.pixelWidth), pixelHeight: Int(grid.pixelHeight),
                                creator: client.creator, labels: request.labels, kind: request.kind,
                                controllerPolicy: request.controllerPolicy, purpose: request.purpose ?? .agent)
        start(Session(info: info, process: process, secrets: secrets, clientMetadata: request.clientMetadata, grid: grid))
        logger.notice("\(LogText.terminalCreated(info), privacy: .public)")
        return CreatedTerminal(terminal: info, secrets: secrets)
    }

    public func signal(_ id: String, _ signal: Int32, by client: ClientIdentity) async throws {
        guard let session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        session.process.signal(signal)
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
        }
        send(frame, to: Array(session.attachments.keys), in: &session)
        sessions[id] = session
        changed()
    }

    public func secrets(for id: String) async -> ProcessSecrets? {
        sessions[id]?.secrets
    }

    public func outputTail(_ id: String, maxBytes: Int) async throws -> TerminalOutputTail {
        guard let session = sessions[id] else { throw PTYProviderError.notFound(id) }
        return TerminalOutputTail(bytes: Data(session.scrollback.suffix(max(0, maxBytes))), grid: session.grid,
                                  state: session.info.state, lastOutputAt: session.info.lastOutputAt,
                                  truncated: session.trimmed || session.scrollback.count > maxBytes)
    }

    public func terminate(_ id: String, by client: ClientIdentity) async throws {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running, session.ending == nil else { return }
        let process = session.process
        let grace = configuration.terminateGrace
        process.signal(SIGHUP)
        session.ending = Task {
            for signal in [SIGTERM, SIGKILL] {
                try? await Task.sleep(for: grace)
                if Task.isCancelled { return }
                process.signal(signal)
            }
        }
        sessions[id] = session
    }

    public func forget(_ id: String, by client: ClientIdentity) async throws {
        guard let session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state != .running else { throw PTYProviderError.conflict("terminal \(id) is running") }
        sessions[id] = nil
        logger.notice("\(LogText.terminalForgotten(id, evicted: false), privacy: .public)")
        changed()
    }

    public func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        guard var session = sessions[id] else { throw PTYProviderError.notFound(id) }
        guard session.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        let attachment = ShellAttachment(provider: self, terminal: id, role: role, replay: session.scrollback, grid: session.grid,
                                         statusReport: session.info.statusReportIfSet, limits: configuration.outputLimits)
        if role == .controller {
            if let previous = session.controller, let demoted = session.attachments[previous] {
                demoted.setRole(.observer)
                send(.role(.observer), to: [previous], in: &session)
            }
            session.controller = attachment.id
            session.info.controller = client.deviceName
        }
        session.attachments[attachment.id] = attachment
        Self.updateCounts(&session)
        sessions[id] = session
        return attachment
    }

    // MARK: - Internal

    func receive(_ frame: StreamFrame, from attachment: UUID, terminal id: String) {
        guard var session = sessions[id], session.controller == attachment, session.info.state == .running else { return }
        switch frame {
        case .input(let bytes):
            session.process.write(bytes)
            session.info.lastInputAt = Date()
            sessions[id] = session
        case .sequencedInput(let seq, let bytes):
            guard let outlet = session.attachments[attachment]?.outlet else { return }
            session.process.write(bytes) { outlet.yield(.inputAck(seq: seq)) }
            session.info.lastInputAt = Date()
            sessions[id] = session
        case .closeInput:
            session.attachments[attachment]?.outlet.yield(.error("closeInput applies only to pipe processes"))
        case .resize(let grid):
            guard grid.columns > 0, grid.rows > 0 else { return }
            session.process.resize(grid)
            session.grid = grid
            session.info.columns = Int(grid.columns)
            session.info.rows = Int(grid.rows)
            session.info.pixelWidth = Int(grid.pixelWidth)
            session.info.pixelHeight = Int(grid.pixelHeight)
            send(.geometry(grid), to: Array(session.attachments.keys), in: &session)
            sessions[id] = session
        default:
            return
        }
    }

    func detach(_ attachment: UUID, terminal id: String) {
        guard var session = sessions[id], let removed = session.attachments.removeValue(forKey: attachment) else { return }
        removed.outlet.finish()
        if session.controller == attachment {
            session.controller = nil
            session.info.controller = nil
        }
        Self.updateCounts(&session)
        sessions[id] = session
    }

    private func handle(_ event: PTYProcess.Event, terminal id: String) {
        guard var session = sessions[id] else { return }
        var notify = false
        switch event {
        case .output(let bytes):
            session.scrollback.append(bytes)
            if session.scrollback.count > configuration.scrollbackLimit {
                session.scrollback.removeFirst(session.scrollback.count - configuration.scrollbackLimit)
                session.trimmed = true
            }
            session.info.lastOutputAt = Date()
            send(.output(bytes), to: Array(session.attachments.keys), in: &session)
            if let title = TitleScanner.lastTitle(in: bytes), title != session.info.title {
                session.info.title = title
                send(.metadata(TerminalMetadata(title: title)), to: Array(session.attachments.keys), in: &session)
                notify = true
            }
        case .exited(let code):
            session.ending?.cancel()
            session.ending = nil
            session.info.state = .exited(code: code)
            let runtime = UInt64(max(0, Date().timeIntervalSince(session.info.createdAt)) * 1000)
            for attachment in session.attachments.values {
                attachment.outlet.yield(.exited(code: code, runtimeMilliseconds: runtime))
                attachment.outlet.finish()
            }
            session.attachments = [:]
            session.controller = nil
            session.info.controller = nil
            Self.updateCounts(&session)
            let keep = configuration.endedRetention.scrollbackBytes
            if session.scrollback.count > keep {
                session.scrollback = Data(session.scrollback.suffix(keep))
                session.trimmed = true
            }
            exits += 1
            session.endedOrder = exits
            logger.notice("\(LogText.terminalExited(id, code: code, seconds: Int(runtime / 1000)), privacy: .public)")
            notify = true
        }
        sessions[id] = session
        if case .exited = event { evictEnded() }
        if notify { changed() }
    }

    /// Forgets the oldest ended terminals past `endedRetention`.
    private func evictEnded() {
        let ended = sessions.values.compactMap { session in session.endedOrder.map { (session.info.id, $0, session.scrollback.count) } }
            .sorted { $0.1 < $1.1 }
            .map { (id: $0.0, bytes: $0.2) }
        for id in configuration.endedRetention.evictions(ended) {
            sessions[id] = nil
            logger.notice("\(LogText.terminalForgotten(id, evicted: true), privacy: .public)")
        }
    }

    private func changed() {
        guard let onChange = configuration.onChange else { return }
        onChange(sessions.values.map(\.info).sorted { $0.createdAt < $1.createdAt })
    }

    /// Delivers a frame; an attachment whose client fell behind is cut off and dropped.
    private func send(_ frame: StreamFrame, to ids: [UUID], in session: inout Session) {
        for id in ids {
            guard let attachment = session.attachments[id], attachment.outlet.yield(frame) == .overflowed else { continue }
            session.attachments[id] = nil
            if session.controller == id {
                session.controller = nil
                session.info.controller = nil
            }
            Self.updateCounts(&session)
            let terminal = session.info.id
            logger.notice("dropped an attachment to \(terminal, privacy: .public): its client fell behind")
        }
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

    private static func clamp(_ value: Int, default fallback: UInt16) -> UInt16 {
        value > 0 ? UInt16(min(value, Int(UInt16.max))) : fallback
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

final class ShellAttachment: TerminalAttachment, @unchecked Sendable {
    let id = UUID()
    let provider: ShellProvider
    let terminal: String
    let replay: Data
    let grid: TerminalGrid
    let statusReport: TerminalStatusReport?
    let outlet: FrameOutlet
    private let lock = NSLock()
    private var currentRole: TerminalRole

    init(provider: ShellProvider, terminal: String, role: TerminalRole, replay: Data, grid: TerminalGrid,
         statusReport: TerminalStatusReport?, limits: FrameOutlet.Limits) {
        self.provider = provider
        self.terminal = terminal
        self.currentRole = role
        self.replay = replay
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
