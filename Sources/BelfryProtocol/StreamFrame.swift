// StreamFrame.swift

import Foundation

/// A PTY's size in cells and in pixels (the `winsize` the PTY gets). Pixel sizes are 0 when
/// unknown; terminals use them for image protocols.
public struct TerminalGrid: Sendable, Hashable, Codable {
    public var columns: UInt16
    public var rows: UInt16
    public var pixelWidth: UInt16
    public var pixelHeight: UInt16

    public init(columns: UInt16, rows: UInt16, pixelWidth: UInt16 = 0, pixelHeight: UInt16 = 0) {
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// Live changes to a terminal's descriptive fields. Nil fields are unchanged; a cleared
/// description is `descriptionCleared: true` (`descriptionChange`).
public struct TerminalMetadata: Sendable, Hashable, Codable {
    public var title: String?
    /// The foreground process's working directory (the shell's when it can't be read).
    public var workingDirectory: String?
    /// The full new label set, when labels changed.
    public var labels: [String: String]?
    /// The PTY's foreground process group (its leader's pid).
    public var foregroundPid: Int32?
    /// The full new tag set, when tags changed (issue 0109).
    public var tags: [String]?
    /// The new description, when it was set (issue 0110).
    public var description: String?
    /// True when the description was cleared; absent otherwise (issue 0110). Never set together
    /// with `description`.
    public var descriptionCleared: Bool?
    /// Set when the server left the create's input untyped (issue 0242), as
    /// `TerminalInfo.inputNotTyped` now shows it; sent once.
    public var inputNotTyped: InputNotTyped?

    public init(title: String? = nil, workingDirectory: String? = nil, labels: [String: String]? = nil,
                foregroundPid: Int32? = nil, tags: [String]? = nil, description: String? = nil,
                descriptionCleared: Bool? = nil, inputNotTyped: InputNotTyped? = nil) {
        self.inputNotTyped = inputNotTyped
        self.tags = tags
        self.description = description
        self.descriptionCleared = descriptionCleared
        self.title = title
        self.workingDirectory = workingDirectory
        self.labels = labels
        self.foregroundPid = foregroundPid
    }

    /// A frame announcing a new description, or its clearing when `description` is nil.
    public static func descriptionChanged(to description: String?) -> TerminalMetadata {
        description.map { TerminalMetadata(description: $0) } ?? TerminalMetadata(descriptionCleared: true)
    }

    public enum DescriptionChange: Sendable, Hashable {
        case set(String)
        case cleared
    }

    /// What this frame says about the description; nil when it is unchanged.
    public var descriptionChange: DescriptionChange? {
        if let description { return .set(description) }
        return descriptionCleared == true ? .cleared : nil
    }
}

/// Where a stream's replay sits in the terminal's output. Offsets count every byte the terminal
/// has output since it started (replayed or not), so the same offset means the same byte on every
/// attach, across a server hand-off too.
public struct ReplayPosition: Sendable, Hashable, Codable {
    /// The offset of the first replayed byte.
    public var start: UInt64
    /// The offset just past the last replayed byte: where the first live `.output` begins.
    public var end: UInt64
    /// Output after the client's `since` fell out of the replay buffer before this attach, so it
    /// is not in the replay.
    public var truncated: Bool
    /// How many bytes were lost: `start - since` when `truncated`, else 0.
    public var droppedBytes: UInt64
    /// Escape sequences that put a just-reset emulator into the terminal's modes as they were at
    /// `start` (issue 0192): feed them before the replay, and don't count them as output. Nil when
    /// a fresh emulator is already in those modes, on a `resume` that isn't `truncated` (the
    /// client kept its screen and its modes), and from older servers.
    public var restore: String?

    public init(start: UInt64, end: UInt64, truncated: Bool, droppedBytes: UInt64, restore: String? = nil) {
        self.start = start
        self.end = end
        self.truncated = truncated
        self.droppedBytes = droppedBytes
        self.restore = restore
    }
}

/// Who controls the terminal now (issue 0194): `TerminalInfo.controller` and `controlledBy`. Both
/// nil when nobody does.
public struct TerminalControl: Sendable, Hashable, Codable {
    /// The controller's display name.
    public var controller: String?
    public var controlledBy: TerminalCreator?
    /// `TerminalInfo.controllerStream` (issue 0243): the name the controlling stream gave itself.
    /// Nil when it gave none, and from older servers.
    public var controllerStream: String?

    public init(controller: String? = nil, controlledBy: TerminalCreator? = nil, controllerStream: String? = nil) {
        self.controller = controller
        self.controlledBy = controlledBy
        self.controllerStream = controllerStream
    }

    /// Nobody controls the terminal.
    public static let uncontrolled = TerminalControl()

    public var isControlled: Bool { controller != nil || controlledBy != nil }
}

/// The name a controller stream gives itself with `stream=` on `/v1/stream` (issue 0243), so two
/// streams of one device key (or one local client name) can tell each other apart. A UUID in any
/// case, kept in lowercase. A client label, never a credential.
public enum ControllerStreamName {
    /// `value` as a UUID in lowercase; nil when it isn't a UUID.
    public static func parse(_ value: String) -> String? {
        UUID(uuidString: value).map { $0.uuidString.lowercased() }
    }

    /// `id` as `stream=` and `replaces=` take it.
    public static func of(_ id: UUID) -> String { id.uuidString.lowercased() }
}

/// How far a client's `sequencedInput` from earlier streams got (issue 0192), sent to a
/// controller once on attach. Counts the same client: the same device key, or the same local
/// client name. Nil fields: no such input reached this terminal.
public struct InputProgress: Sendable, Hashable, Codable {
    /// The highest seq whose bytes were all written to the PTY.
    public var written: UInt64?
    /// The highest seq the terminal took (not refused): written, or still waiting to be written,
    /// which it will be unless the process ends first. Never below `written`. A client resends
    /// only what comes after this.
    public var accepted: UInt64?

    public init(written: UInt64? = nil, accepted: UInt64? = nil) {
        self.written = written
        self.accepted = accepted
    }
}

/// Why a `/v1/stream` attach was refused, sent just before the refusal's `.error` frame. The
/// `.error` text and the close are unchanged; match on `reason` (`StreamRefusalReason`), not the
/// text. Only refusals with a listed reason send one.
public struct StreamRefusal: Sendable, Hashable, Codable {
    public var reason: String
    /// The same text as the `.error` frame that follows.
    public var message: String

    public init(reason: String, message: String) {
        self.reason = reason
        self.message = message
    }
}

/// The `StreamRefusal.reason` values this server sends. Plain strings rather than an enum, so new
/// reasons reach older clients unchanged.
public enum StreamRefusalReason {
    /// `since` is past the terminal's output (a different terminal, or one that restarted under
    /// the same id). Reattach with `since=0`.
    public static let sincePastEnd = "sincePastEnd"
    /// The server can't report output offsets. Reattach without `since`.
    public static let offsetsUnsupported = "offsetsUnsupported"
    /// `since` or `resume` is malformed, or `resume` came without `since`.
    public static let badReplayParams = "badReplayParams"
}

/// A `/v1/stream` attach's `since` and `resume` query items (`ServerCapability.streamReplayTruncation`).
public struct StreamReplayRequest: Sendable, Hashable {
    /// The client's last-seen output offset (`StreamOutputCursor.offset`), or 0 on a first attach.
    public var since: UInt64
    /// Replay only the output after `since` when all of it is still buffered, for a client that
    /// kept its screen. Otherwise (and when truncated) the whole buffer is replayed.
    public var resume: Bool

    public init(since: UInt64, resume: Bool = false) {
        self.since = since
        self.resume = resume
    }

    public struct Invalid: Error, Sendable, Equatable {
        public var message: String

        public init(message: String) {
            self.message = message
        }
    }

    public var queryItems: [(name: String, value: String)] {
        [(BelfryPaths.since, String(since))] + (resume ? [(BelfryPaths.resume, "1")] : [])
    }

    /// The request in a `/v1/stream` query, or nil when it has neither item. `since` must be
    /// decimal digits that fit a `UInt64`; `resume` is 1 or 0 and needs `since`.
    public static func parse(_ query: [String: String]) throws(Invalid) -> StreamReplayRequest? {
        let resume: Bool
        switch query[BelfryPaths.resume] {
        case nil, "0": resume = false
        case "1": resume = true
        default: throw Invalid(message: "resume must be 1 or 0")
        }
        guard let text = query[BelfryPaths.since] else {
            if resume { throw Invalid(message: "resume needs since") }
            return nil
        }
        guard !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let since = UInt64(text) else {
            throw Invalid(message: "since must be a byte offset")
        }
        return StreamReplayRequest(since: since, resume: resume)
    }

    /// The position of a replay of `buffered` bytes ending at output offset `end`. `since` past
    /// `end` is treated as `end`.
    public func position(buffered: Int, end: UInt64) -> ReplayPosition {
        let bufferStart = end - min(end, UInt64(max(0, buffered)))
        let since = min(self.since, end)
        let truncated = since < bufferStart
        return ReplayPosition(start: resume && !truncated ? since : bufferStart, end: end, truncated: truncated,
                              droppedBytes: truncated ? bufferStart - since : 0)
    }
}

/// Follows a stream's output offset: feed it every frame, in order. Once a `.replayPosition` has
/// arrived, `offset` is the offset just past the last output byte seen (replay and live), which
/// is the `since` to reattach with.
public struct StreamOutputCursor: Sendable, Equatable {
    public private(set) var replayPosition: ReplayPosition?
    public private(set) var offset: UInt64?

    public init() {}

    public mutating func track(_ frame: StreamFrame) {
        switch frame {
        case .replayPosition(let position):
            replayPosition = position
            offset = position.start
        case .replay(let bytes), .output(let bytes):
            offset? += UInt64(bytes.count)
        default:
            break
        }
    }
}

/// One binary WebSocket message on a terminal stream: a 1-byte type, then the payload.
/// WebSocket already delimits messages, so there is no length prefix. Integers are big-endian.
/// Kinds are only ever added; a client skips a kind it doesn't know (`DecodeError.unknownType`).
/// Liveness is WebSocket ping/pong, not a frame.
public enum StreamFrame: Sendable, Equatable {
    /// Server → client: scrollback captured before this client attached. Sent first, then
    /// `.replayEnd`. Clients must not answer terminal queries (DA, DSR) found in replay.
    case replay(Data)
    /// Server → client: the replay is complete; every later output frame is live. Always sent,
    /// even when there was nothing to replay.
    case replayEnd
    /// Server → client: live bytes the PTY produced.
    case output(Data)
    /// Client → server: keystrokes and pastes. Refused from observers.
    case input(Data)
    /// Client → server: the controller's new grid. Refused from observers.
    case resize(TerminalGrid)
    /// Server → client: the PTY's grid, sent on attach and whenever the controller resizes.
    case geometry(TerminalGrid)
    /// Server → client: the process ended, with its exit status and how long it ran.
    case exited(code: Int32, runtimeMilliseconds: UInt64)
    /// Server → client: this client's role changed (e.g. a new controller demoted it).
    case role(TerminalRole)
    /// Server → client: a refused frame or another problem; the stream stays open.
    case error(String)
    /// Server → client: the title, working directory, labels or foreground process changed. JSON
    /// payload.
    case metadata(TerminalMetadata)
    /// Client → server: input with a client-chosen sequence number, answered by `.inputAck`.
    /// Refused from observers.
    case sequencedInput(seq: UInt64, Data)
    /// Server → client: the input with this sequence number was written to the PTY or pipe.
    /// It acknowledges the write, not the program acting on it.
    case inputAck(seq: UInt64)
    /// Client → server: end of file on a pipe process's stdin. Refused from observers.
    case closeInput
    /// Server → client: attention or status changed (and on attach, when either is set). JSON.
    case status(TerminalStatusReport)
    /// Server → client: where the replay sits in the terminal's output, sent first (before any
    /// `.replay`) and only to a client that asked with `BelfryPaths.since`. JSON.
    case replayPosition(ReplayPosition)
    /// Server → client: why the attach was refused, just before the refusal's `.error` frame.
    /// JSON.
    case refusal(StreamRefusal)
    /// Server → client: a process in the terminal asks the client to act (issue 0168). Sent only
    /// to the controller, only for a token it listed in its attach (`ClientAdvertisement`); never
    /// to observers and never in the replay. Answered by `.clientReply`. JSON.
    case clientRequest(ClientRequest)
    /// Client → server: the answer to a `.clientRequest`. Only the stream it was sent to may
    /// answer it; any other is ignored. JSON.
    case clientReply(ClientRequestReply)
    /// Server → client: how far this client's earlier `sequencedInput` got, once, to a controller
    /// on attach, after `.replayEnd` (issue 0192). JSON.
    case inputProgress(InputProgress)
    /// Server → client: the terminal's controller was set, replaced or went away (issue 0194).
    /// Sent to every attached stream but the new controller's own. JSON.
    case control(TerminalControl)

    enum Kind: UInt8 {
        case output = 1, input, resize, geometry, exited, role, error, replay, replayEnd, metadata
        case sequencedInput, inputAck, closeInput, status, replayPosition, refusal
        case clientRequest, clientReply, inputProgress, control
    }

    public enum DecodeError: Error, Equatable {
        case empty
        case unknownType(UInt8)
        case malformed(UInt8)
    }

    public func encoded() -> Data {
        var data = Data()
        switch self {
        case .replay(let bytes):
            data.append(Kind.replay.rawValue)
            data.append(bytes)
        case .replayEnd:
            data.append(Kind.replayEnd.rawValue)
        case .output(let bytes):
            data.append(Kind.output.rawValue)
            data.append(bytes)
        case .input(let bytes):
            data.append(Kind.input.rawValue)
            data.append(bytes)
        case .resize(let grid):
            data.append(Kind.resize.rawValue)
            data.appendGrid(grid)
        case .geometry(let grid):
            data.append(Kind.geometry.rawValue)
            data.appendGrid(grid)
        case .exited(let code, let runtime):
            data.append(Kind.exited.rawValue)
            data.appendBigEndian(UInt32(bitPattern: code))
            data.appendBigEndian(runtime)
        case .role(let role):
            data.append(Kind.role.rawValue)
            data.append(Data(role.rawValue.utf8))
        case .error(let message):
            data.append(Kind.error.rawValue)
            data.append(Data(message.utf8))
        case .metadata(let metadata):
            data.append(Kind.metadata.rawValue)
            data.append((try? BelfryJSON.encoder().encode(metadata)) ?? Data("{}".utf8))
        case .sequencedInput(let seq, let bytes):
            data.append(Kind.sequencedInput.rawValue)
            data.appendBigEndian(seq)
            data.append(bytes)
        case .inputAck(let seq):
            data.append(Kind.inputAck.rawValue)
            data.appendBigEndian(seq)
        case .closeInput:
            data.append(Kind.closeInput.rawValue)
        case .status(let report):
            data.append(Kind.status.rawValue)
            data.append((try? BelfryJSON.encoder().encode(report)) ?? Data("{}".utf8))
        case .replayPosition(let position):
            data.append(Kind.replayPosition.rawValue)
            data.append((try? BelfryJSON.encoder().encode(position)) ?? Data("{}".utf8))
        case .refusal(let refusal):
            data.append(Kind.refusal.rawValue)
            data.append((try? BelfryJSON.encoder().encode(refusal)) ?? Data("{}".utf8))
        case .clientRequest(let request):
            data.append(Kind.clientRequest.rawValue)
            data.append((try? BelfryJSON.encoder().encode(request)) ?? Data("{}".utf8))
        case .clientReply(let reply):
            data.append(Kind.clientReply.rawValue)
            data.append((try? BelfryJSON.encoder().encode(reply)) ?? Data("{}".utf8))
        case .inputProgress(let progress):
            data.append(Kind.inputProgress.rawValue)
            data.append((try? BelfryJSON.encoder().encode(progress)) ?? Data("{}".utf8))
        case .control(let control):
            data.append(Kind.control.rawValue)
            data.append((try? BelfryJSON.encoder().encode(control)) ?? Data("{}".utf8))
        }
        return data
    }

    public init(decoding data: Data) throws(DecodeError) {
        guard let first = data.first else { throw .empty }
        guard let kind = Kind(rawValue: first) else { throw .unknownType(first) }
        let payload = Data(data.dropFirst())
        switch kind {
        case .replay:
            self = .replay(payload)
        case .replayEnd:
            guard payload.isEmpty else { throw .malformed(first) }
            self = .replayEnd
        case .output:
            self = .output(payload)
        case .input:
            self = .input(payload)
        case .resize, .geometry:
            guard payload.count == 8 else { throw .malformed(first) }
            let grid = TerminalGrid(columns: payload.bigEndian(at: 0), rows: payload.bigEndian(at: 2),
                                    pixelWidth: payload.bigEndian(at: 4), pixelHeight: payload.bigEndian(at: 6))
            self = kind == .resize ? .resize(grid) : .geometry(grid)
        case .exited:
            guard payload.count == 12 else { throw .malformed(first) }
            let code: UInt32 = payload.bigEndian(at: 0)
            self = .exited(code: Int32(bitPattern: code), runtimeMilliseconds: payload.bigEndian(at: 4))
        case .role:
            guard let role = TerminalRole(rawValue: String(decoding: payload, as: UTF8.self)) else {
                throw .malformed(first)
            }
            self = .role(role)
        case .error:
            self = .error(String(decoding: payload, as: UTF8.self))
        case .metadata:
            guard let metadata = try? BelfryJSON.decoder().decodeUntrusted(TerminalMetadata.self, from: payload) else {
                throw .malformed(first)
            }
            self = .metadata(metadata)
        case .sequencedInput:
            guard payload.count >= 8 else { throw .malformed(first) }
            self = .sequencedInput(seq: payload.bigEndian(at: 0), Data(payload.dropFirst(8)))
        case .inputAck:
            guard payload.count == 8 else { throw .malformed(first) }
            self = .inputAck(seq: payload.bigEndian(at: 0))
        case .closeInput:
            guard payload.isEmpty else { throw .malformed(first) }
            self = .closeInput
        case .status:
            guard let report = try? BelfryJSON.decoder().decodeUntrusted(TerminalStatusReport.self, from: payload) else {
                throw .malformed(first)
            }
            self = .status(report)
        case .replayPosition:
            guard let position = try? BelfryJSON.decoder().decodeUntrusted(ReplayPosition.self, from: payload) else {
                throw .malformed(first)
            }
            self = .replayPosition(position)
        case .refusal:
            guard let refusal = try? BelfryJSON.decoder().decodeUntrusted(StreamRefusal.self, from: payload) else {
                throw .malformed(first)
            }
            self = .refusal(refusal)
        case .clientRequest:
            guard let request = try? BelfryJSON.decoder().decodeUntrusted(ClientRequest.self, from: payload,
                                                                           maxDepth: ClientKindRequests.maxFrameDepth) else {
                throw .malformed(first)
            }
            self = .clientRequest(request)
        case .clientReply:
            guard let reply = try? BelfryJSON.decoder().decodeUntrusted(ClientRequestReply.self, from: payload,
                                                                         maxDepth: ClientKindRequests.maxFrameDepth) else {
                throw .malformed(first)
            }
            self = .clientReply(reply)
        case .inputProgress:
            guard let progress = try? BelfryJSON.decoder().decodeUntrusted(InputProgress.self, from: payload) else {
                throw .malformed(first)
            }
            self = .inputProgress(progress)
        case .control:
            guard let control = try? BelfryJSON.decoder().decodeUntrusted(TerminalControl.self, from: payload) else {
                throw .malformed(first)
            }
            self = .control(control)
        }
    }

    /// Whether only a controller may send this frame.
    public var requiresController: Bool {
        switch self {
        case .input, .resize, .sequencedInput, .closeInput: true
        default: false
        }
    }
}

extension Data {
    fileprivate mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func appendGrid(_ grid: TerminalGrid) {
        for value in [grid.columns, grid.rows, grid.pixelWidth, grid.pixelHeight] { appendBigEndian(value) }
    }

    fileprivate func bigEndian<T: FixedWidthInteger>(at offset: Int) -> T {
        let start = startIndex + offset
        return (0..<MemoryLayout<T>.size).reduce(T(0)) { $0 << 8 | T(self[start + $1]) }
    }
}
