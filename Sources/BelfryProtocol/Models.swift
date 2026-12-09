// Models.swift

import Foundation

/// The remote protocol version. Independent of any PTY host's local protocol.
public enum BelfryProtocolVersion {
    public static let current = 1
    public static let supported: ClosedRange<Int> = 1...1

    /// The highest version both sides support, or nil when the ranges don't overlap.
    public static func negotiate(local: ClosedRange<Int> = supported, remote: ClosedRange<Int>) -> Int? {
        let low = max(local.lowerBound, remote.lowerBound)
        let high = min(local.upperBound, remote.upperBound)
        return low <= high ? high : nil
    }
}

public enum BelfryPaths {
    public static let info = "/v1/info"
    public static let terminals = "/v1/terminals"
    /// WebSocket; query `terminal=<id>&role=controller|observer`.
    public static let stream = "/v1/stream"
    /// GET: the calling device as the server sees it, with its permissions (`DeviceInfo`).
    public static let device = "/v1/device"

    public static func terminal(_ id: String) -> String { "\(terminals)/\(id)" }
    /// POST: drop an exited terminal's record once the client has shown it.
    public static func forget(_ id: String) -> String { "\(terminals)/\(id)/forget" }
}

public struct ServerInfo: Codable, Sendable, Equatable {
    public var name: String
    public var serverVersion: String
    public var protocolMin: Int
    public var protocolMax: Int
    /// The server's pinned public-key hash, hex. See `KeyPin`.
    public var keyHash: String

    public init(name: String, serverVersion: String, protocolRange: ClosedRange<Int> = BelfryProtocolVersion.supported,
                keyHash: String) {
        self.name = name
        self.serverVersion = serverVersion
        self.protocolMin = protocolRange.lowerBound
        self.protocolMax = protocolRange.upperBound
        self.keyHash = keyHash
    }

    public var protocolRange: ClosedRange<Int> { protocolMin...max(protocolMin, protocolMax) }
}

/// The calling device as the server knows it. Only the server's user changes permissions.
public struct DeviceInfo: Codable, Sendable, Equatable {
    public var deviceName: String
    /// The device's `KeyPin`, hex.
    public var keyHash: String
    /// Permission names: `controlOwn` (create terminals; control, end and forget the ones it
    /// created), `observeOthers` (observe terminals other devices created), `observeLocal`
    /// (observe terminals the server's own user opened), `mcp`. Ignore names you don't know.
    public var permissions: [String]

    public init(deviceName: String, keyHash: String, permissions: [String]) {
        self.deviceName = deviceName
        self.keyHash = keyHash
        self.permissions = permissions
    }
}

public enum TerminalRole: String, Codable, Sendable, CaseIterable {
    /// Sends input and sets the PTY size. One per terminal.
    case controller
    /// Read-only; receives output and the controller's grid size.
    case observer
}

public enum TerminalState: Codable, Sendable, Equatable {
    case running
    case exited(code: Int32)
}

/// The device that created a terminal through Belfry. Nil on `TerminalInfo` means the server's
/// own user opened it locally; host apps use this to keep remote terminals out of local
/// session restore.
public struct TerminalOwner: Codable, Sendable, Hashable {
    public var deviceName: String
    /// The creating device's `KeyPin`, hex.
    public var keyHash: String

    public init(deviceName: String, keyHash: String) {
        self.deviceName = deviceName
        self.keyHash = keyHash
    }
}

public struct TerminalInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var workingDirectory: String?
    public var command: String?
    public var pid: Int32?
    public var createdAt: Date
    public var lastOutputAt: Date?
    public var columns: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Display name of the controlling client, nil when detached.
    public var controller: String?
    public var observerCount: Int
    public var state: TerminalState
    public var owner: TerminalOwner?

    public init(id: String, title: String, workingDirectory: String? = nil, command: String? = nil,
                pid: Int32? = nil, createdAt: Date, lastOutputAt: Date? = nil, columns: Int, rows: Int,
                pixelWidth: Int = 0, pixelHeight: Int = 0, controller: String? = nil, observerCount: Int = 0, state: TerminalState = .running,
                owner: TerminalOwner? = nil) {
        self.id = id
        self.title = title
        self.workingDirectory = workingDirectory
        self.command = command
        self.pid = pid
        self.createdAt = createdAt
        self.lastOutputAt = lastOutputAt
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.controller = controller
        self.observerCount = observerCount
        self.state = state
        self.owner = owner
    }
}

public struct CreateTerminalRequest: Codable, Sendable, Equatable {
    public var workingDirectory: String?
    public var command: String?
    public var columns: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(workingDirectory: String? = nil, command: String? = nil, columns: Int = 80, rows: Int = 24,
                pixelWidth: Int = 0, pixelHeight: Int = 0) {
        self.workingDirectory = workingDirectory
        self.command = command
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct ErrorBody: Codable, Sendable, Equatable {
    public var error: String
    public init(error: String) { self.error = error }
}

public enum BelfryJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
