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

/// Live changes to a terminal's descriptive fields. Nil fields are unchanged.
public struct TerminalMetadata: Sendable, Hashable, Codable {
    public var title: String?
    /// The foreground process's working directory (the shell's when it can't be read).
    public var workingDirectory: String?
    /// The full new label set, when labels changed.
    public var labels: [String: String]?
    /// The PTY's foreground process group (its leader's pid).
    public var foregroundPid: Int32?

    public init(title: String? = nil, workingDirectory: String? = nil, labels: [String: String]? = nil,
                foregroundPid: Int32? = nil) {
        self.title = title
        self.workingDirectory = workingDirectory
        self.labels = labels
        self.foregroundPid = foregroundPid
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

    enum Kind: UInt8 {
        case output = 1, input, resize, geometry, exited, role, error, replay, replayEnd, metadata
        case sequencedInput, inputAck, closeInput, status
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
            guard let metadata = try? BelfryJSON.decoder().decode(TerminalMetadata.self, from: payload) else {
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
            guard let report = try? BelfryJSON.decoder().decode(TerminalStatusReport.self, from: payload) else {
                throw .malformed(first)
            }
            self = .status(report)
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
