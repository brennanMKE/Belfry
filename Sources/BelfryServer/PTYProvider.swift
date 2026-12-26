// PTYProvider.swift

import BelfryProtocol
import Foundation

/// Who is asking: a paired device (with `keyHash`), or a same-user client on this Mac (with
/// `localClient`), or the server's own user with neither.
public struct ClientIdentity: Sendable, Hashable {
    /// Display name, shown as a terminal's controller.
    public var deviceName: String
    public var keyHash: String?
    /// A local client's self-declared name (`batty`, `kolo`, `browser`).
    public var localClient: String?
    /// The name this attach gives its controller stream (`BelfryPaths.streamName`, issue 0243),
    /// recorded as `TerminalInfo.controllerStream` when it takes control. Nil outside a controller
    /// attach that named one.
    public var controllerStream: String?
    /// The stream this attach replaces (`BelfryPaths.replaces`, issue 0243): `ifUncontrolled` may
    /// take control from it. Only with `controllerStream`.
    public var replacesStream: String?

    public init(deviceName: String, keyHash: String? = nil, localClient: String? = nil,
                controllerStream: String? = nil, replacesStream: String? = nil) {
        self.deviceName = deviceName
        self.keyHash = keyHash
        self.localClient = localClient
        self.controllerStream = controllerStream
        self.replacesStream = replacesStream
    }

    /// A same-user client on this Mac.
    public static func local(_ client: String, displayName: String? = nil) -> ClientIdentity {
        ClientIdentity(deviceName: displayName ?? client, localClient: client)
    }

    /// What a provider records as the creator of terminals this client creates.
    public var creator: TerminalCreator? {
        if let keyHash { return .device(name: deviceName, keyHash: keyHash) }
        return localClient.map { .local(client: $0) }
    }

    /// What a provider records as `TerminalInfo.client` (issue 0109): a local client's own name,
    /// else the name a device declared at create.
    public func appName(declared: String?) -> String? {
        localClient ?? declared
    }

    @available(*, deprecated, message: "Use creator")
    public var owner: TerminalOwner? {
        keyHash.map { TerminalOwner(deviceName: deviceName, keyHash: $0) }
    }

    /// Whether this client created `terminal`: the same device key, or the same local client name.
    public func isCreator(of terminal: TerminalInfo) -> Bool {
        isSame(as: terminal.creator)
    }

    /// Whether this client controls `terminal` (`TerminalInfo.controlledBy`), by the same rule as
    /// `isCreator(of:)`. True for any of its streams, a stale one included.
    public func isController(of terminal: TerminalInfo) -> Bool {
        isSame(as: terminal.controlledBy)
    }

    /// Whether an `ifUncontrolled` attach may take control of `terminal`, which someone controls:
    /// only from itself (`isController(of:)`), and then (issue 0243) only when this attach names
    /// no stream, the controller named none (a client from before the names), or the controller's
    /// name is this attach's `controllerStream` or `replacesStream`.
    public func mayTakeControl(of terminal: TerminalInfo) -> Bool {
        guard isController(of: terminal) else { return false }
        guard let controllerStream, let held = terminal.controllerStream else { return true }
        return held == controllerStream || held == replacesStream
    }

    private func isSame(as other: TerminalCreator?) -> Bool {
        switch other {
        case .device(_, let hash): hash == keyHash
        case .local(let client): keyHash == nil && client == localClient
        case .unknown, nil: false
        }
    }
}

public enum PTYProviderError: Error, Sendable, Equatable {
    case notFound(String)
    /// The calling device may not do this.
    case notPermitted(String)
    /// The terminal's state doesn't allow it (forgetting a running terminal, attaching to an
    /// exited one).
    case conflict(String)
    case spawnFailed(String)
    /// The request's contents are invalid (labels out of range, say). HTTP 400.
    case invalidRequest(String)
    /// `attachIfUncontrolled` found another client controlling the terminal. A stream closes
    /// with `BelfryCloseCode.controlled`; HTTP 409.
    case controlled(String)
    /// A stream attach refused with a `StreamRefusal` reason: `offsetsUnsupported` is HTTP 409,
    /// the others 400.
    case refused(StreamRefusal)

    var isControlled: Bool {
        if case .controlled = self { true } else { false }
    }

    /// An observer refused because the terminal already has `max` (`TerminalLimits.maxObservers`).
    public static func tooManyObservers(_ id: String, max: Int) -> PTYProviderError {
        .conflict("terminal \(id) already has \(max) observers")
    }
}

/// A change to a terminal's annotations, already validated and authorized by the server
/// (`ProcessAccess`). The provider stores it and tells attached clients: `.labels` in a
/// `metadata` frame, `.attention` and `.status` in a `status` frame, `.tags` in a `metadata` frame
/// (`TerminalMetadata.tags`), `.description` in a `metadata` frame
/// (`TerminalMetadata.descriptionChanged(to:)`).
public enum TerminalAnnotation: Sendable, Equatable {
    /// The complete new label set.
    case labels([String: String])
    case attention(TerminalAttention)
    /// Nil clears it.
    case status(TerminalStatus?)
    /// The complete new tag set, unique and sorted (issue 0109).
    case tags([String])
    /// The new description, already valid (`TerminalDescription`); nil clears it (issue 0110).
    case description(String?)
}

/// The seam between Belfry and whatever owns the PTYs: Batty's BattyHost through a gateway, a
/// test provider, or a standalone one later. Belfry never spawns processes itself.
public protocol PTYProvider: Sendable {
    func terminals() async -> [TerminalInfo]
    /// An element at once, then one after `terminals()` may have changed other than in
    /// `lastOutputAt` and `lastInputAt` (issue 0259). Changes may share an element, but one after
    /// the reader took the last always gives another, so `terminals()` read after each element
    /// misses none. An element for no change is harmless. The default ends at once.
    func terminalChanges() async -> AsyncStream<Void>
    /// True when `terminalChanges()` is implemented, so a server can offer `terminals/1`. The
    /// default is false.
    var reportsTerminalChanges: Bool { get }
    /// Records `client.creator`, `client.appName(declared: request.client)` as `TerminalInfo.client`,
    /// the request's labels, tags (`TerminalTags.normalized`), description, kind and controller policy. Generates the
    /// process's secrets (`ProcessSecrets.generate()`), puts the ones in `exportSecrets` and
    /// `BELFRY_TERMINAL_ID` in its environment, keeps them for `secrets(for:)`, and returns them
    /// only here. Throws `conflict` for a kind it can't host. Never logs secrets. When
    /// `typesInput`, writes `request.input` to the PTY once the shell is ready (after its first
    /// output, or when `pastesInput`, as pastes once its line editor reads; with a bounded
    /// fallback), never before and never in place of the shell; never logs it.
    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal
    func terminate(_ id: String, by client: ClientIdentity) async throws
    /// Drops an exited terminal's record. Throws `conflict` while it is still running.
    func forget(_ id: String, by client: ClientIdentity) async throws
    /// Opens a stream and enforces one controller per terminal (a second controller demotes
    /// the first with `.role(.observer)`). Doesn't cap observers; the servers use the
    /// `maxObservers` variant. The replay snapshot and the live subscription must be
    /// taken atomically, so no output is lost or repeated between them. A controller sets
    /// `TerminalInfo.controller` to `client.deviceName` and `controlledBy` to `client.creator`.
    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment
    /// Attaches as controller only when nobody controls the terminal or `client` already does
    /// (`ClientIdentity.isController(of:)`: the same device key, or the same local client name),
    /// by `ClientIdentity.mayTakeControl(of:)` when the provider `namesControllerStreams`.
    /// Taking it from its own earlier attachment, a stale one or a live one, demotes that one with
    /// `.role(.observer)` as `attach` does. Another client's control throws `controlled` and
    /// changes nothing: that controller keeps control and gets no `.role` frame. The provider
    /// records `client.creator` as `TerminalInfo.controlledBy` whenever it records a controller.
    /// The check and the take must be one step, with no suspension between them. The default
    /// throws `conflict`, since a check made apart from the attach could demote a controller
    /// that arrived in between.
    func attachIfUncontrolled(_ id: String, for client: ClientIdentity) async throws -> any TerminalAttachment
    /// `attach`, or `attachIfUncontrolled` with `ifUncontrolled`, holding the terminal to
    /// `maxObservers` observers in the same step as the attach (issue 0154), so concurrent
    /// requests can't share one free slot. An observer past the cap throws
    /// `PTYProviderError.tooManyObservers`. A controller is never refused: when the controller it
    /// replaces can't become an observer, that attachment ends with a last
    /// `.error(BelfryCloseReason.displaced)` frame (the server closes it with 4004, `BelfryCloseCode.displaced`) instead of
    /// `.role(.observer)`. The servers attach through this. The default checks a snapshot of
    /// `terminals()` before attaching, which a burst of requests can get past.
    func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool, maxObservers: Int,
                for client: ClientIdentity) async throws -> any TerminalAttachment
    /// True when `attachIfUncontrolled` is implemented, so the server advertises
    /// `ServerCapability.streamIfUncontrolled`. The default is false.
    var attachesIfUncontrolled: Bool { get }
    /// True when attachments report `replayEndOffset` and `outputOffset(of:)` answers, so the
    /// server takes `since` (`StreamReplayRequest`) and advertises
    /// `ServerCapability.streamReplayTruncation`. The default is false.
    var tracksOutputOffsets: Bool { get }
    /// How many bytes of output the terminal has produced since it started (the offset of its
    /// next byte); it never decreases. Nil for an unknown id, or when the provider doesn't track
    /// it (the default).
    func outputOffset(of id: String) async -> UInt64?
    /// Applies an annotation the server has checked. Throws `notFound` for an unknown id.
    func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws
    /// The secrets made at create, for the server to check a caller's secret against.
    func secrets(for id: String) async -> ProcessSecrets?
    /// The last `maxBytes` of the terminal's replay buffer (what an attach would replay), with
    /// its grid and state taken at the same moment. Works on exited terminals until they are
    /// forgotten or evicted. Must not attach, count as an observer, or change any role. Throws
    /// `notFound` for an unknown id. The default throws `conflict` (409).
    func outputTail(_ id: String, maxBytes: Int) async throws -> TerminalOutputTail
    /// The pid of the terminal's foreground process group leader now, or nil when it has none
    /// (or the terminal is unknown or has ended). `processes/1` calls it every tick to follow a
    /// terminal. The default is `TerminalInfo.foregroundPid`, as last sampled.
    func foregroundPid(of id: String) async -> Int32?
    /// The kept records (issue 0097) of those of `ids` it has, including terminals it no longer
    /// lists (`lost`, or ended and evicted). The default has none: the server answers status from
    /// `terminals()` alone.
    func terminalRecords(_ ids: [String]) async -> [String: TerminalRecord]
    /// True when records outlive the process (a restart), so the server advertises
    /// `ServerCapability.terminalRecords`. The default is false.
    var keepsTerminalRecords: Bool { get }
    /// Ends the controller's attachment with a last `.error(BelfryCloseReason.detached)` frame, so
    /// the server closes its stream with 4003 (`BelfryCloseCode.detached`), and leaves the
    /// terminal running with no controller; observers stay (issue 0143). Throws `notFound` for an
    /// unknown id and `conflict` when it has exited or nobody controls it. The default throws
    /// `conflict`.
    func releaseControl(_ id: String) async throws
    /// True when `releaseControl` is implemented, so the server advertises
    /// `ServerCapability.terminalRelease`. The default is false.
    var releasesControl: Bool { get }
    /// True when terminals carry `TerminalInfo.number`, so the server advertises
    /// `ServerCapability.terminalNumbers`. The default is false.
    var numbersTerminals: Bool { get }
    /// True when ended terminals carry `TerminalInfo.endedAt`, so the server advertises
    /// `ServerCapability.terminalsEndedAt`. The default is false.
    var reportsEndTimes: Bool { get }
    /// True when `create` types `CreateTerminalRequest.input`, so the server advertises
    /// `ServerCapability.terminalsInput`; otherwise the server refuses a create with `input`.
    /// The default is false.
    var typesInput: Bool { get }
    /// True when typed input waits for the shell's line editor (the shell, as the foreground
    /// group, turning bracketed paste on) and goes as bracketed pastes, and its keystroke
    /// fallback types only what `InputNotTyped.problem(with:)` passes, reporting the rest as
    /// `TerminalInfo.inputNotTyped` (issue 0242); so the server advertises
    /// `ServerCapability.terminalsInputPaste`. The default is false.
    var pastesInput: Bool { get }
    /// True when attachments carry `replayRestore`, so the server advertises
    /// `ServerCapability.streamModes`. The default is false.
    var restoresModes: Bool { get }
    /// True when controller attachments carry `inputProgress`, so the server advertises
    /// `ServerCapability.streamInputProgress`. The default is false.
    var reportsInputProgress: Bool { get }
    /// True when attachments get `.control` frames when the controller changes, so the server
    /// advertises `ServerCapability.streamControl`. The default is false.
    var reportsControl: Bool { get }
    /// True when a controller attach records `ClientIdentity.controllerStream` as
    /// `TerminalInfo.controllerStream` and `ifUncontrolled` checks `ClientIdentity.mayTakeControl(of:)`
    /// (issue 0243), so the server advertises `ServerCapability.streamControllerStream`. The
    /// default is false.
    var namesControllerStreams: Bool { get }
    /// How much of each terminal's newest output is kept for replay (`ServerInfo.outputKeptBytes`).
    /// The default is nil.
    var outputKeptBytes: Int? { get }
    /// The running terminals `terminate` has begun ending and that haven't exited yet (issue
    /// 0253), across a hand-off. A run start doesn't adopt them. The default is none.
    func endingTerminals() async -> Set<String>
}

extension PTYProvider {
    public func foregroundPid(of id: String) async -> Int32? {
        await terminals().first { $0.id == id && $0.state == .running }?.foregroundPid
    }

    public func outputTail(_ id: String, maxBytes: Int) async throws -> TerminalOutputTail {
        throw PTYProviderError.conflict("this server can't read output without attaching")
    }

    public func attachIfUncontrolled(_ id: String, for client: ClientIdentity) async throws -> any TerminalAttachment {
        throw PTYProviderError.conflict("this server can't attach only when uncontrolled")
    }

    public func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool, maxObservers: Int,
                       for client: ClientIdentity) async throws -> any TerminalAttachment {
        if role == .observer { try await BelfryServer.checkObservers(id, provider: self, max: maxObservers) }
        return ifUncontrolled ? try await attachIfUncontrolled(id, for: client) : try await attach(id, role: role, for: client)
    }

    public var attachesIfUncontrolled: Bool { false }

    public var tracksOutputOffsets: Bool { false }

    public func outputOffset(of id: String) async -> UInt64? { nil }

    public func terminalRecords(_ ids: [String]) async -> [String: TerminalRecord] { [:] }

    public var keepsTerminalRecords: Bool { false }

    public func releaseControl(_ id: String) async throws {
        throw PTYProviderError.conflict("this server can't release a terminal's controller")
    }

    public var releasesControl: Bool { false }

    public var numbersTerminals: Bool { false }

    public var reportsEndTimes: Bool { false }

    public func terminalChanges() async -> AsyncStream<Void> { AsyncStream { $0.finish() } }

    public var reportsTerminalChanges: Bool { false }

    public var typesInput: Bool { false }

    public var pastesInput: Bool { false }

    public var restoresModes: Bool { false }

    public var reportsInputProgress: Bool { false }

    public var reportsControl: Bool { false }

    public var namesControllerStreams: Bool { false }

    public var outputKeptBytes: Int? { nil }

    public func endingTerminals() async -> Set<String> { [] }
}

/// Answers `GET /v1/terminals/{id}` and `POST /v1/terminals/status` from a provider's list and
/// records (issue 0097). A terminal `canSee` refuses reads as `unknown`, exactly like one the
/// server never had, so its existence doesn't leak.
public enum TerminalStatusLookup {
    public static func statuses(_ ids: [String], in provider: any PTYProvider,
                                canSee: (TerminalCreator?) -> Bool) async -> [TerminalRecordStatus] {
        let unique = Set(ids)
        let wanted = Array(unique)
        // Records first: a terminal created after this read is then live in the list below, and
        // one that ended after it is listed as exited, so the list always wins.
        let records = await provider.terminalRecords(wanted)
        let live = Dictionary(await provider.terminals().filter { unique.contains($0.id) }.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        var answers: [String: TerminalRecordStatus] = [:]
        for id in wanted {
            if let info = live[id] {
                guard canSee(info.creator) else { continue }
                var record = records[id] ?? TerminalRecord(info)
                record.title = info.title
                record.labels = info.labels
                record.client = info.client
                record.tags = info.tags
                record.description = info.description
                record.lastControlledAt = info.lastControlledAt
                record.lastControlledBy = info.lastControlledBy
                record.lastControllerStream = info.lastControllerStream
                record.lastOutputAt = info.lastOutputAt
                record.lastInputAt = info.lastInputAt
                switch info.state {
                case .running:
                    record.state = .running
                    if provider.tracksOutputOffsets, let offset = await provider.outputOffset(of: id) { record.outputOffset = offset }
                case .exited(let code):
                    record.state = .exited
                    if record.exitCode == nil { record.exitCode = code }
                case .unknown:
                    record.state = .unknown
                }
                answers[id] = TerminalRecordStatus(id: id, state: record.state, record: record, terminal: info)
            } else if let record = records[id], canSee(record.creator) {
                answers[id] = TerminalRecordStatus(id: id, state: record.state, record: record)
            }
        }
        return ids.map { answers[$0] ?? .unknown($0) }
    }

    /// Why a batch is refused, or nil when it may be answered.
    public static func problem(with request: TerminalStatusRequest) -> String? {
        request.ids.count > TerminalStatusRequest.maxIDs ? "at most \(TerminalStatusRequest.maxIDs) ids" : nil
    }
}

/// A suffix of a terminal's replay buffer, from `PTYProvider.outputTail`.
public struct TerminalOutputTail: Sendable, Equatable {
    /// The newest bytes, unaltered, oldest first.
    public var bytes: Data
    public var grid: TerminalGrid
    public var state: TerminalState
    public var lastOutputAt: Date?
    /// Output older than `bytes` exists or existed: the buffer holds more, or has dropped some.
    public var truncated: Bool

    public init(bytes: Data, grid: TerminalGrid, state: TerminalState, lastOutputAt: Date?, truncated: Bool) {
        self.bytes = bytes
        self.grid = grid
        self.state = state
        self.lastOutputAt = lastOutputAt
        self.truncated = truncated
    }
}

public protocol TerminalAttachment: Sendable {
    var role: TerminalRole { get async }
    /// Scrollback captured at attach. The server sends it as `.replay` frames, then
    /// `.replayEnd`, then `.geometry`, then `frames`.
    var replay: Data { get }
    /// The terminal's output offset just past `replay`'s last byte (`PTYProvider.outputOffset(of:)`),
    /// taken in the same step as `replay`; the first live `.output` starts here. Nil when the
    /// provider doesn't track offsets (the default).
    var replayEndOffset: UInt64? { get }
    /// Escape sequences that put a just-reset emulator into the terminal's modes as they were at
    /// `replay`'s first byte (issue 0192); the server sends them ahead of the replay unless the
    /// client resumes. Empty when there are none (the default).
    var replayRestore: Data { get }
    /// For a controller: how far the same client's `sequencedInput` from earlier streams got,
    /// taken at attach (issue 0192). The server sends it after `.replayEnd`. Nil for observers and
    /// by default.
    var inputProgress: InputProgress? { get }
    /// The PTY's grid at attach.
    var grid: TerminalGrid { get }
    /// Attention and status at attach, sent after `.geometry` when non-nil. Nil when neither is set.
    var statusReport: TerminalStatusReport? { get }
    /// Live frames after attach: `.output`, `.geometry`, `.metadata`, `.status`, `.inputAck` (to the
    /// sender only), `.role`, `.control`, `.exited`, `.error`. Finishes
    /// when the terminal exits or the attachment ends. Replay frames here are dropped. Bound it
    /// (`FrameOutlet`), so a client that stops reading can't make the server hold output without limit.
    var frames: AsyncStream<StreamFrame> { get }
    /// A frame from the client, already checked by `StreamGate`. Answer `.sequencedInput` with
    /// `.inputAck(seq)` once its bytes are written.
    func receive(_ frame: StreamFrame) async
    func detach() async
}

extension TerminalAttachment {
    public var statusReport: TerminalStatusReport? { nil }

    public var replayEndOffset: UInt64? { nil }

    public var replayRestore: Data { Data() }

    public var inputProgress: InputProgress? { nil }
}

extension TerminalInfo {
    /// What a new attachment sends after `.geometry`: nil when there is no attention or status.
    public var statusReportIfSet: TerminalStatusReport? {
        attention.level == .none && attention.reason == nil && status == nil ? nil : statusReport
    }
}

/// Role enforcement on frames from the client, independent of the provider, so an observer is
/// refused here even if a provider forgets to check.
public enum StreamGate {
    /// Whether a provider's live frame may go to the client.
    public static func isLiveServerFrame(_ frame: StreamFrame) -> Bool {
        switch frame {
        case .output, .geometry, .metadata, .exited, .role, .error, .inputAck, .status, .control: true
        case .replay, .replayEnd, .replayPosition, .refusal, .input, .resize, .sequencedInput, .closeInput,
             .clientRequest, .clientReply, .inputProgress: false
        }
    }

    public enum Decision: Equatable, Sendable {
        case forward
        case refuse(StreamFrame)
    }

    /// The largest grid a client may ask for; a PTY far beyond any screen only makes programs
    /// allocate huge buffers.
    public static let maxGridCells: UInt16 = 4096

    public static func check(_ frame: StreamFrame, role: TerminalRole) -> Decision {
        if frame.requiresController && role != .controller {
            return .refuse(.error("observers can't send input or resize"))
        }
        switch frame {
        case .resize(let grid) where grid.columns == 0 || grid.rows == 0
            || grid.columns > maxGridCells || grid.rows > maxGridCells:
            return .refuse(.error("grid out of range"))
        case .input, .resize, .sequencedInput, .closeInput: return .forward
        default: return .refuse(.error("not a client frame"))
        }
    }
}
