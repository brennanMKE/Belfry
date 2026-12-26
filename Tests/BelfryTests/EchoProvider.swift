// EchoProvider.swift

import BelfryProtocol
import BelfryServer
import Foundation

/// An in-process PTYProvider for tests: each terminal echoes controller input back as output to
/// every attached client and keeps it as scrollback. No processes. As a `LocalPTYProvider` it
/// records local spawns and signals; TERM, INT, HUP and KILL end the terminal. Scrollback past
/// `scrollbackLimit` bytes is dropped from the front; `outputOffset` counts every byte.
actor EchoProvider: LocalPTYProvider {
    private struct Terminal {
        var info: TerminalInfo
        var secrets: ProcessSecrets
        var scrollback = Data()
        var outputOffset: UInt64 = 0
        var attachments: [UUID: EchoAttachment] = [:]
        var controller: UUID?
        /// `CreateTerminalRequest.input`, typed (echoed) after the first output, as a shell would.
        var pendingInput: Data?
    }

    private var terminals: [String: Terminal] = [:] {
        didSet { for watcher in watchers { watcher.yield() } }
    }
    private var nextID = 1
    private(set) var localRequests: [LocalCreateRequest] = []
    /// Every create's `input`, in order: what a real shell would have run.
    private(set) var typed: [String] = []
    private(set) var signals: [(id: String, signal: Int32)] = []
    private var metadata: [String: String] = [:]
    private let scrollbackLimit: Int
    /// Records only the provider has (lost or evicted terminals), for status tests.
    private var records: [String: TerminalRecord] = [:]

    func setRecord(_ record: TerminalRecord) { records[record.id] = record }

    /// Changes a terminal's listed fields as a newer provider might (values this build doesn't know).
    func update(_ id: String, _ change: (inout TerminalInfo) -> Void) {
        change(&terminals[id]!.info)
    }

    /// Sends `frame` to every client attached to `id`, as the process's provider would.
    func send(_ frame: StreamFrame, to id: String) {
        for attachment in terminals[id]?.attachments.values.map(\.self) ?? [] { attachment.continuation.yield(frame) }
    }

    func terminalRecords(_ ids: [String]) async -> [String: TerminalRecord] {
        records.filter { ids.contains($0.key) }
    }

    private var watchers: [AsyncStream<Void>.Continuation] = []

    nonisolated var reportsTerminalChanges: Bool { true }

    func terminalChanges() async -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        watchers.append(continuation)
        continuation.yield()
        return stream
    }

    /// False: a server from before `ifUncontrolled`, which doesn't list it.
    nonisolated let conditionalAttach: Bool

    init(scrollbackLimit: Int = .max, conditionalAttach: Bool = true) {
        self.scrollbackLimit = scrollbackLimit
        self.conditionalAttach = conditionalAttach
    }

    private func append(_ bytes: Data, to terminal: inout Terminal) {
        terminal.scrollback.append(bytes)
        terminal.outputOffset += UInt64(bytes.count)
        if terminal.scrollback.count > scrollbackLimit {
            terminal.scrollback = Data(terminal.scrollback.suffix(scrollbackLimit))
        }
    }

    func createLocal(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        localRequests.append(request)
        var created = try await create(CreateTerminalRequest(workingDirectory: request.workingDirectory, command: request.displayName,
                                                      columns: request.columns, rows: request.rows, labels: request.labels,
                                                      kind: request.kind, controllerPolicy: request.controllerPolicy,
                                                      exportSecrets: request.exportSecrets, purpose: request.purpose,
                                                      tags: request.tags, description: request.terminalDescription), for: client)
        metadata[created.id] = request.clientMetadata
        if let parent = request.parent {
            terminals[created.id]?.info.parent = parent
            created.terminal.parent = parent
        }
        return created
    }

    func clientMetadata(for id: String) async throws -> String? {
        guard terminals[id] != nil else { throw PTYProviderError.notFound(id) }
        return metadata[id]
    }

    func setClientMetadata(_ id: String, _ metadata: String?) async throws {
        guard terminals[id] != nil else { throw PTYProviderError.notFound(id) }
        self.metadata[id] = metadata
    }

    func signal(_ id: String, _ signal: Int32, by client: ClientIdentity) async throws {
        guard terminals[id] != nil else { throw PTYProviderError.notFound(id) }
        signals.append((id, signal))
        if [1, 2, 9, 15].contains(signal) { try await terminate(id, by: client) }
    }

    /// Gives a terminal a process id, as a real provider would.
    func setPID(_ id: String, _ pid: Int32) {
        terminals[id]?.info.pid = pid
    }

    /// Gives a terminal the program a real provider would have exec'd (issue 0222).
    func setExecutable(_ id: String, _ path: String?) {
        terminals[id]?.info.executable = path
    }

    /// Sets what `foregroundPid(of:)` reports, as a real provider's sampler would.
    func setForegroundPid(_ id: String, _ pid: Int32?) {
        terminals[id]?.info.foregroundPid = pid
    }

    func terminals() async -> [TerminalInfo] {
        terminals.values.map(\.info).sorted { $0.id < $1.id }
    }

    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        guard request.kind == .terminal else { throw PTYProviderError.conflict("no pipes here") }
        let id = "t\(nextID)"
        nextID += 1
        let info = TerminalInfo(id: id, title: request.command ?? "echo", workingDirectory: request.workingDirectory,
                                command: request.command, createdAt: Date(), columns: request.columns,
                                rows: request.rows, pixelWidth: request.pixelWidth, pixelHeight: request.pixelHeight,
                                creator: client.creator, client: client.appName(declared: request.client), labels: request.labels,
                                tags: TerminalTags.normalized(request.tags), description: request.description, kind: request.kind,
                                controllerPolicy: request.controllerPolicy, purpose: request.purpose ?? .interactive)
        let secrets = ProcessSecrets.generate()
        if let input = request.input { typed.append(input) }
        terminals[id] = Terminal(info: info, secrets: secrets, pendingInput: request.input.map { Data($0.utf8) })
        return CreatedTerminal(terminal: info, secrets: secrets)
    }

    func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws {
        guard var terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        let frame: StreamFrame
        switch annotation {
        case .labels(let labels):
            terminal.info.labels = labels
            frame = .metadata(TerminalMetadata(labels: labels))
        case .attention(let attention):
            if attention != terminal.info.attention { terminal.info.lastAttentionAt = Date() }
            terminal.info.attention = attention
            frame = .status(terminal.info.statusReport)
        case .status(let status):
            terminal.info.status = status
            frame = .status(terminal.info.statusReport)
        case .tags(let tags):
            terminal.info.tags = tags
            frame = .metadata(TerminalMetadata(tags: tags))
        case .description(let description):
            terminal.info.description = description
            frame = .metadata(.descriptionChanged(to: description))
        }
        for attachment in terminal.attachments.values { attachment.continuation.yield(frame) }
        terminals[id] = terminal
    }

    func secrets(for id: String) async -> ProcessSecrets? { terminals[id]?.secrets }

    func outputTail(_ id: String, maxBytes: Int) async throws -> TerminalOutputTail {
        guard let terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        let info = terminal.info
        return TerminalOutputTail(bytes: terminal.scrollback.suffix(maxBytes),
                                  grid: TerminalGrid(columns: UInt16(info.columns), rows: UInt16(info.rows)),
                                  state: info.state, lastOutputAt: info.lastOutputAt,
                                  truncated: terminal.scrollback.count > maxBytes)
    }

    /// Appends `bytes` to the scrollback as if the process printed them.
    func print(_ bytes: Data, to id: String) {
        guard var terminal = terminals[id] else { return }
        append(bytes, to: &terminal)
        terminal.info.lastOutputAt = Date()
        for attachment in terminal.attachments.values { attachment.continuation.yield(.output(bytes)) }
        if let input = terminal.pendingInput {
            terminal.pendingInput = nil
            append(input, to: &terminal)
            for attachment in terminal.attachments.values { attachment.continuation.yield(.output(input)) }
        }
        terminals[id] = terminal
    }

    nonisolated var typesInput: Bool { true }

    /// When set, `terminate` only marks a terminal ending, as a shell's SIGHUP does; `finishEnding` ends it.
    /// `reportsEnding` false: `endingTerminals` stays empty, as a provider that can't tell.
    var slowExits = false
    private var reportsEnding = true
    private var ending: Set<String> = []

    func setSlowExits(_ slow: Bool, reported: Bool = true) {
        slowExits = slow
        reportsEnding = reported
    }

    /// Runs at the start of an `endingTerminals` after `skippedEndingQueries` more: an ordering seam for tests.
    private var beforeEndingQuery: (@Sendable () async -> Void)?
    private var skippedEndingQueries = 0

    func runBeforeEndingQuery(skipping: Int = 0, _ body: @escaping @Sendable () async -> Void) {
        skippedEndingQueries = skipping
        beforeEndingQuery = body
    }

    func endingTerminals() async -> Set<String> {
        if let body = beforeEndingQuery {
            if skippedEndingQueries > 0 {
                skippedEndingQueries -= 1
            } else {
                beforeEndingQuery = nil
                await body()
            }
        }
        return reportsEnding ? ending : []
    }

    func finishEnding() async {
        let ids = ending
        ending = []
        for id in ids { try? await endNow(id) }
    }

    func terminate(_ id: String, by client: ClientIdentity) async throws {
        guard terminals[id] != nil else { throw PTYProviderError.notFound(id) }
        if slowExits {
            if terminals[id]?.info.state == .running { ending.insert(id) }
            return
        }
        try await endNow(id)
    }

    private func endNow(_ id: String) async throws {
        guard var terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        terminal.info.state = .exited(code: 0)
        let runtime = UInt64(max(0, Date().timeIntervalSince(terminal.info.createdAt)) * 1000)
        for attachment in terminal.attachments.values {
            attachment.continuation.yield(.exited(code: 0, runtimeMilliseconds: runtime))
            attachment.continuation.finish()
        }
        terminal.attachments = [:]
        terminal.controller = nil
        terminal.info.controller = nil
        terminal.info.controlledBy = nil
        terminal.info.controllerStream = nil
        terminal.info.observerCount = 0
        terminals[id] = terminal
    }

    func forget(_ id: String, by client: ClientIdentity) async throws {
        guard let terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        guard terminal.info.state != .running else { throw PTYProviderError.conflict("terminal \(id) is running") }
        terminals[id] = nil
    }

    /// Runs inside the next `attach`, before it attaches: an ordering seam for tests.
    private var beforeAttach: (@Sendable () async -> Void)?

    func runBeforeNextAttach(_ body: @escaping @Sendable () async -> Void) { beforeAttach = body }

    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        if let body = beforeAttach {
            beforeAttach = nil
            await body()
        }
        return try attach(id, role: role, ifUncontrolled: false, maxObservers: nil, for: client)
    }

    func attachIfUncontrolled(_ id: String, for client: ClientIdentity) async throws -> any TerminalAttachment {
        try attach(id, role: .controller, ifUncontrolled: true, maxObservers: nil, for: client)
    }

    func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool, maxObservers: Int,
                for client: ClientIdentity) async throws -> any TerminalAttachment {
        if let body = beforeAttach {
            beforeAttach = nil
            await body()
        }
        return try attach(id, role: role, ifUncontrolled: ifUncontrolled, maxObservers: Optional(maxObservers), for: client)
    }

    nonisolated var attachesIfUncontrolled: Bool { conditionalAttach }

    nonisolated var namesControllerStreams: Bool { true }

    nonisolated var tracksOutputOffsets: Bool { true }

    func outputOffset(of id: String) async -> UInt64? { terminals[id]?.outputOffset }

    private func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool, maxObservers: Int?,
                        for client: ClientIdentity) throws -> any TerminalAttachment {
        guard var terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        guard terminal.info.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        if ifUncontrolled, terminal.controller != nil, !client.mayTakeControl(of: terminal.info) {
            throw PTYProviderError.controlled("terminal \(id) is controlled by another client")
        }
        let full = maxObservers.map { terminal.info.observerCount >= $0 } ?? false
        if role == .observer, full, let maxObservers { throw PTYProviderError.tooManyObservers(id, max: maxObservers) }
        let grid = TerminalGrid(columns: UInt16(terminal.info.columns), rows: UInt16(terminal.info.rows),
                                pixelWidth: UInt16(terminal.info.pixelWidth), pixelHeight: UInt16(terminal.info.pixelHeight))
        let attachment = EchoAttachment(provider: self, terminal: id, role: role, replay: terminal.scrollback,
                                        replayEndOffset: terminal.outputOffset, grid: grid, statusReport: terminal.info.statusReportIfSet)
        if role == .controller {
            if let previous = terminal.controller, let replaced = terminal.attachments[previous] {
                if full {
                    terminal.attachments[previous] = nil
                    replaced.continuation.yield(.error(BelfryCloseReason.displaced))
                    replaced.continuation.finish()
                } else {
                    replaced.setRole(.observer)
                    replaced.continuation.yield(.role(.observer))
                }
            }
            terminal.controller = attachment.id
            terminal.info.controller = client.deviceName
            terminal.info.controlledBy = client.creator
            terminal.info.controllerStream = client.controllerStream
            terminal.info.lastControlledAt = nil
        }
        terminal.attachments[attachment.id] = attachment
        terminal.info.observerCount = terminal.attachments.count - (terminal.controller == nil ? 0 : 1)
        terminals[id] = terminal
        return attachment
    }

    func receive(_ frame: StreamFrame, from attachment: UUID, terminal id: String) {
        guard var terminal = terminals[id], terminal.controller == attachment else { return }
        if case .input = frame { terminal.info.lastInputAt = Date() }
        if case .sequencedInput = frame { terminal.info.lastInputAt = Date() }
        switch frame {
        case .input(let bytes) where bytes.starts(with: Data("title ".utf8)):
            let title = String(decoding: bytes.dropFirst(6), as: UTF8.self)
            terminal.info.title = title
            for other in terminal.attachments.values { other.continuation.yield(.metadata(TerminalMetadata(title: title))) }
        case .input(let bytes):
            append(bytes, to: &terminal)
            terminal.info.lastOutputAt = Date()
            for other in terminal.attachments.values { other.continuation.yield(.output(bytes)) }
        case .sequencedInput(let seq, let bytes):
            append(bytes, to: &terminal)
            for other in terminal.attachments.values { other.continuation.yield(.output(bytes)) }
            terminal.attachments[attachment]?.continuation.yield(.inputAck(seq: seq))
        case .resize(let grid):
            terminal.info.columns = Int(grid.columns)
            terminal.info.rows = Int(grid.rows)
            terminal.info.pixelWidth = Int(grid.pixelWidth)
            terminal.info.pixelHeight = Int(grid.pixelHeight)
            for other in terminal.attachments.values { other.continuation.yield(.geometry(grid)) }
        default:
            return
        }
        terminals[id] = terminal
    }

    func detach(_ attachment: UUID, terminal id: String) {
        guard var terminal = terminals[id], let removed = terminal.attachments.removeValue(forKey: attachment) else { return }
        removed.continuation.finish()
        if terminal.controller == attachment {
            terminal.controller = nil
            terminal.info.controller = nil
            terminal.info.controlledBy = nil
            terminal.info.controllerStream = nil
            terminal.info.lastControlledAt = Date()
        }
        terminal.info.observerCount = terminal.attachments.count - (terminal.controller == nil ? 0 : 1)
        terminals[id] = terminal
    }

    nonisolated var releasesControl: Bool { true }

    func releaseControl(_ id: String) async throws {
        guard var terminal = terminals[id] else { throw PTYProviderError.notFound(id) }
        guard let controller = terminal.controller, let removed = terminal.attachments.removeValue(forKey: controller) else {
            throw PTYProviderError.conflict("nobody controls terminal \(id)")
        }
        removed.continuation.yield(.error(BelfryCloseReason.detached))
        removed.continuation.finish()
        terminal.controller = nil
        terminal.info.controller = nil
        terminal.info.controlledBy = nil
        terminal.info.controllerStream = nil
        terminal.info.lastControlledAt = Date()
        terminal.info.observerCount = terminal.attachments.count
        terminals[id] = terminal
    }

    func info(_ id: String) -> TerminalInfo? { terminals[id]?.info }
}

final class EchoAttachment: TerminalAttachment, @unchecked Sendable {
    let id = UUID()
    let provider: EchoProvider
    let terminal: String
    let replay: Data
    let replayEndOffset: UInt64?
    let grid: TerminalGrid
    let statusReport: TerminalStatusReport?
    let frames: AsyncStream<StreamFrame>
    let continuation: AsyncStream<StreamFrame>.Continuation
    private let lock = NSLock()
    private var currentRole: TerminalRole

    init(provider: EchoProvider, terminal: String, role: TerminalRole, replay: Data, replayEndOffset: UInt64?,
         grid: TerminalGrid, statusReport: TerminalStatusReport?) {
        self.provider = provider
        self.terminal = terminal
        self.currentRole = role
        self.replay = replay
        self.replayEndOffset = replayEndOffset
        self.grid = grid
        self.statusReport = statusReport
        (frames, continuation) = AsyncStream.makeStream()
    }

    var role: TerminalRole { lock.withLock { currentRole } }

    func setRole(_ role: TerminalRole) { lock.withLock { currentRole = role } }

    func receive(_ frame: StreamFrame) async {
        await provider.receive(frame, from: id, terminal: terminal)
    }

    func detach() async {
        await provider.detach(id, terminal: terminal)
    }
}
