// TerminalRecords.swift

import Foundation

/// Where a terminal is in its life, as `GET /v1/terminals/{id}` and `POST /v1/terminals/status`
/// report it (issue 0097).
public enum TerminalLifecycle: String, Codable, Sendable, CaseIterable {
    case running
    /// It ended on this server; the record has its exit code (or signal) and time.
    case exited
    /// It was running when the server stopped without a hand-off; its process is gone. `endedAt`
    /// is when the server found it lost: the next start.
    case lost
    /// This server never had the id, its record expired or was forgotten, or the calling device
    /// may not see it. The three are deliberately indistinguishable.
    case unknown

    /// A value from a newer server reads as `unknown`.
    public init(from decoder: any Decoder) throws {
        self = TerminalLifecycle(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// What a server keeps about a terminal it has run: kept across restarts, in its data folder,
/// until 7 days after it ended or until it is forgotten. Holds no output, environment or secrets.
public struct TerminalRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    /// The live title while the server still lists the terminal; empty once it doesn't. Records
    /// never store titles (issue 0126).
    public var title: String
    public var labels: [String: String]
    /// Who created it; nil for the server's own user.
    public var creator: TerminalCreator?
    /// `TerminalInfo.client`: the creating app's name, when it gave one.
    public var client: String?
    /// `TerminalInfo.tags` as last set.
    public var tags: [String]
    /// `TerminalInfo.description` as last set (issue 0110).
    public var description: String?
    /// `TerminalInfo.lastControlledAt` as of the last write (issue 0111).
    public var lastControlledAt: Date?
    /// `TerminalInfo.lastControlledBy` as of the last write (issue 0186).
    public var lastControlledBy: TerminalCreator?
    /// `TerminalInfo.lastControllerStream` as of the last write (issue 0243).
    public var lastControllerStream: String?
    /// `TerminalInfo.parent` (issue 0208).
    public var parent: String?
    /// `TerminalInfo.lastOutputAt` and `.lastInputAt` as of the last write (issue 0113). A running
    /// terminal's record is rewritten at most every few minutes while it is active, so a `lost`
    /// terminal's times can be that much behind.
    public var lastOutputAt: Date?
    public var lastInputAt: Date?
    public var kind: TerminalKind
    public var purpose: TerminalPurpose
    public var createdAt: Date
    /// `running`, `exited` or `lost`; never `unknown`.
    public var state: TerminalLifecycle
    /// When it exited, or when the server found it lost; nil while running.
    public var endedAt: Date?
    /// The exit code for `exited`: 128 + N when signal N ended it, as shells report it.
    public var exitCode: Int32?
    /// The signal that ended it, when one did.
    public var signal: Int32?
    /// Bytes of output it had produced (`TerminalInfo` offsets, issue 0086), as of the last
    /// write: its exit, or the latest status read for a running one. Nil when unknown.
    public var outputOffset: UInt64?

    public init(id: String, title: String, labels: [String: String] = [:], creator: TerminalCreator? = nil,
                kind: TerminalKind = .terminal, purpose: TerminalPurpose = .interactive, createdAt: Date,
                state: TerminalLifecycle = .running, endedAt: Date? = nil, exitCode: Int32? = nil, signal: Int32? = nil,
                outputOffset: UInt64? = nil, client: String? = nil, tags: [String] = [], description: String? = nil,
                lastControlledAt: Date? = nil, lastOutputAt: Date? = nil, lastInputAt: Date? = nil,
                lastControlledBy: TerminalCreator? = nil, parent: String? = nil, lastControllerStream: String? = nil) {
        self.parent = parent
        self.lastControllerStream = lastControllerStream
        self.lastControlledAt = lastControlledAt
        self.lastControlledBy = lastControlledBy
        self.lastOutputAt = lastOutputAt
        self.lastInputAt = lastInputAt
        self.client = client
        self.tags = tags
        self.description = description
        self.id = id
        self.title = title
        self.labels = labels
        self.creator = creator
        self.kind = kind
        self.purpose = purpose
        self.createdAt = createdAt
        self.state = state
        self.endedAt = endedAt
        self.exitCode = exitCode
        self.signal = signal
        self.outputOffset = outputOffset
    }

    /// The record of a terminal as the server lists it; `exited` without `endedAt`.
    public init(_ info: TerminalInfo, outputOffset: UInt64? = nil) {
        var code: Int32?
        if case .exited(let exit) = info.state { code = exit }
        self.init(id: info.id, title: info.title, labels: info.labels, creator: info.creator, kind: info.kind,
                  purpose: info.purpose, createdAt: info.createdAt, state: code == nil ? .running : .exited,
                  exitCode: code, outputOffset: outputOffset, client: info.client, tags: info.tags,
                  description: info.description, lastControlledAt: info.lastControlledAt,
                  lastOutputAt: info.lastOutputAt, lastInputAt: info.lastInputAt, lastControlledBy: info.lastControlledBy,
                  parent: info.parent, lastControllerStream: info.lastControllerStream)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, labels, creator, kind, purpose, createdAt, state, endedAt, exitCode, signal, outputOffset, client, tags
        case description, lastControlledAt, lastOutputAt, lastInputAt, lastControlledBy, parent, lastControllerStream
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                  labels: try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:],
                  creator: try c.decodeIfPresent(TerminalCreator.self, forKey: .creator),
                  kind: try c.decodeIfPresent(TerminalKind.self, forKey: .kind) ?? .terminal,
                  purpose: try c.decodeIfPresent(TerminalPurpose.self, forKey: .purpose) ?? .interactive,
                  createdAt: try c.decode(Date.self, forKey: .createdAt),
                  state: try c.decode(TerminalLifecycle.self, forKey: .state),
                  endedAt: try c.decodeIfPresent(Date.self, forKey: .endedAt),
                  exitCode: try c.decodeIfPresent(Int32.self, forKey: .exitCode),
                  signal: try c.decodeIfPresent(Int32.self, forKey: .signal),
                  outputOffset: try c.decodeIfPresent(UInt64.self, forKey: .outputOffset),
                  client: try c.decodeIfPresent(String.self, forKey: .client),
                  tags: try c.decodeIfPresent([String].self, forKey: .tags) ?? [],
                  description: try c.decodeIfPresent(String.self, forKey: .description),
                  lastControlledAt: try c.decodeIfPresent(Date.self, forKey: .lastControlledAt),
                  lastOutputAt: try c.decodeIfPresent(Date.self, forKey: .lastOutputAt),
                  lastInputAt: try c.decodeIfPresent(Date.self, forKey: .lastInputAt),
                  lastControlledBy: try c.decodeIfPresent(TerminalCreator.self, forKey: .lastControlledBy),
                  parent: try c.decodeIfPresent(String.self, forKey: .parent),
                  lastControllerStream: try c.decodeIfPresent(String.self, forKey: .lastControllerStream))
    }
}

/// One terminal's answer from `GET /v1/terminals/{id}` or `POST /v1/terminals/status`.
public struct TerminalRecordStatus: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var state: TerminalLifecycle
    /// What the server keeps about it; nil for `unknown`.
    public var record: TerminalRecord?
    /// The terminal as `GET /v1/terminals` lists it, while the server still lists it (running, or
    /// exited and not yet forgotten or evicted); nil otherwise.
    public var terminal: TerminalInfo?

    public init(id: String, state: TerminalLifecycle, record: TerminalRecord? = nil, terminal: TerminalInfo? = nil) {
        self.id = id
        self.state = state
        self.record = record
        self.terminal = terminal
    }

    public static func unknown(_ id: String) -> TerminalRecordStatus {
        TerminalRecordStatus(id: id, state: .unknown)
    }

    public var endedAt: Date? { record?.endedAt }
    public var exitCode: Int32? { record?.exitCode }
    public var signal: Int32? { record?.signal }
}

/// `POST /v1/terminals/status`: up to `maxIDs` ids, answered in the same order.
public struct TerminalStatusRequest: Codable, Sendable, Equatable {
    public static let maxIDs = 256
    public var ids: [String]

    public init(ids: [String]) {
        self.ids = ids
    }
}

public struct TerminalStatusResponse: Codable, Sendable, Equatable {
    /// One per requested id, in the request's order (repeats included).
    public var terminals: [TerminalRecordStatus]

    public init(terminals: [TerminalRecordStatus]) {
        self.terminals = terminals
    }
}
