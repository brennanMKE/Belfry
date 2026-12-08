// StreamFrame.swift

import Foundation

/// One binary WebSocket message on a terminal stream: a 1-byte type, then the payload.
/// WebSocket already delimits messages, so there is no length prefix.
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
    case resize(columns: UInt16, rows: UInt16)
    /// Server → client: the PTY's grid, sent on attach and whenever the controller resizes.
    case geometry(columns: UInt16, rows: UInt16)
    /// Server → client: the process ended.
    case exited(code: Int32)
    /// Server → client: this client's role changed (e.g. a new controller demoted it).
    case role(TerminalRole)
    /// Server → client: a refused frame or another problem; the stream stays open.
    case error(String)

    enum Kind: UInt8 {
        case output = 1, input, resize, geometry, exited, role, error, replay, replayEnd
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
        case .resize(let columns, let rows):
            data.append(Kind.resize.rawValue)
            data.appendBigEndian(columns)
            data.appendBigEndian(rows)
        case .geometry(let columns, let rows):
            data.append(Kind.geometry.rawValue)
            data.appendBigEndian(columns)
            data.appendBigEndian(rows)
        case .exited(let code):
            data.append(Kind.exited.rawValue)
            data.appendBigEndian(UInt32(bitPattern: code))
        case .role(let role):
            data.append(Kind.role.rawValue)
            data.append(Data(role.rawValue.utf8))
        case .error(let message):
            data.append(Kind.error.rawValue)
            data.append(Data(message.utf8))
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
            guard payload.count == 4 else { throw .malformed(first) }
            let columns = payload.bigEndianUInt16(at: 0)
            let rows = payload.bigEndianUInt16(at: 2)
            self = kind == .resize ? .resize(columns: columns, rows: rows) : .geometry(columns: columns, rows: rows)
        case .exited:
            guard payload.count == 4 else { throw .malformed(first) }
            self = .exited(code: Int32(bitPattern: payload.bigEndianUInt32(at: 0)))
        case .role:
            guard let role = TerminalRole(rawValue: String(decoding: payload, as: UTF8.self)) else {
                throw .malformed(first)
            }
            self = .role(role)
        case .error:
            self = .error(String(decoding: payload, as: UTF8.self))
        }
    }

    /// Whether only a controller may send this frame.
    public var requiresController: Bool {
        switch self {
        case .input, .resize: true
        default: false
        }
    }
}

extension Data {
    fileprivate mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate func bigEndianUInt16(at offset: Int) -> UInt16 {
        let start = startIndex + offset
        return UInt16(self[start]) << 8 | UInt16(self[start + 1])
    }

    fileprivate func bigEndianUInt32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(self[start + $1]) }
    }
}
