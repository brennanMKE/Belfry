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
    /// GET takes repeated `label=key=value` filters, ANDed.
    public static let terminals = "/v1/terminals"
    /// WebSocket; query `terminal=<id>&role=controller|observer`, and `ifUncontrolled=1` with
    /// `role=controller` to take control only when nobody else holds it (else close 4002,
    /// `BelfryCloseCode.controlled`). The caller's own control (`TerminalInfo.controlledBy`) counts
    /// as free: the call takes it and demotes the earlier stream.
    public static let stream = "/v1/stream"
    /// The `/v1/stream` query item that makes a controller attach conditional.
    public static let ifUncontrolled = "ifUncontrolled"
    /// The `/v1/stream` query item with the client's last-seen output offset (decimal bytes,
    /// `StreamReplayRequest`): the stream opens with a `.replayPosition` frame saying whether the
    /// replay covers everything since then. Past the terminal's output: an `error` frame and 1008.
    public static let since = "since"
    /// With `since`, `resume=1` replays only the output after `since` when it is all still buffered.
    public static let resume = "resume"
    /// GET: the calling device as the server sees it, with its permissions (`DeviceInfo`).
    public static let device = "/v1/device"

    /// POST `TerminalStatusRequest`, answered with `TerminalStatusResponse` (issue 0097).
    public static let terminalStatus = "/v1/terminals/status"

    /// GET answers `TerminalRecordStatus` (issue 0097); DELETE ends the terminal.
    public static func terminal(_ id: String) -> String { "\(terminals)/\(id)" }
    /// POST: drop an exited terminal's record once the client has shown it.
    public static func forget(_ id: String) -> String { "\(terminals)/\(id)/forget" }
    /// GET with `TerminalOutputRequest.query`: recent output without attaching.
    public static func output(_ id: String) -> String { "\(terminals)/\(id)/output" }
}

/// Feature entries in `ServerInfo.capabilities`. A server that predates one ignores the request
/// it describes, so a client checks for it first.
public enum ServerCapability {
    /// `/v1/stream` accepts `ifUncontrolled=1` (`BelfryPaths.ifUncontrolled`) and refuses with
    /// close 4002 when another client controls the terminal; the caller's own control (the same
    /// device, or the same local client) is taken, not refused.
    public static let streamIfUncontrolled = "stream.ifUncontrolled"
    /// `/v1/stream` accepts `since` and `resume` (`StreamReplayRequest`) and answers with a
    /// `.replayPosition` frame. A server without it ignores both and sends no such frame.
    public static let streamReplayTruncation = "stream.replayTruncation"
    /// Every `/v1/stream` attach sends `geometry` before any `replay` frame (after
    /// `replayPosition`), as well as after `replayEnd`. A server without it sends it only after.
    public static let streamGeometryFirst = "stream.geometryFirst"
    /// `logs/1` `show` honours `LogShowParams.until`. Listed only alongside a `logs/1` entry.
    public static let logsShowUntil = "logs.showUntil"
    /// A `git/1` `status` subscription takes `GitService.Request.rescan`. Listed only alongside a
    /// `git/1` entry.
    public static let gitRescan = "git.rescan"
    /// `host/1` snapshots can carry `HostSnapshot.Thermal.cpuTemperatureCelsius`, `fanCount` and
    /// `fanRPM` (`HostService.Group.thermalSensors`). Listed only alongside a `host/1` entry whose
    /// reader has sensors.
    public static let hostThermalSensors = "host.thermalSensors"
    /// `processes/1` `process` snapshots can carry `ProcessDetail.workingDirectory`
    /// (`ProcessesService.Group.workingDirectory`). Listed only alongside a `processes/1` entry
    /// whose reader fills the group.
    public static let processesWorkingDirectory = "processes.workingDirectory"
    /// `GET /v1/terminals/{id}` and `POST /v1/terminals/status` answer `TerminalRecordStatus`
    /// (issue 0097). A server without it answers the GET 404 (no such route).
    public static let terminalStatus = "terminals.status"
    /// The server keeps terminal records in its data folder across restarts (7 days after they
    /// end, or until forgotten), so a terminal from before a restart reads as `lost` or `exited`,
    /// not `unknown`. Listed only alongside `terminalStatus`.
    public static let terminalRecords = "terminals.records"
    /// `ServerInfo.instanceID` is set.
    public static let serverInstanceID = "server.instanceID"
    /// `ServerInfo.instance` is set (issue 0096).
    public static let serverInstance = "server.instance"
    /// PIN pairing (`BelfryPaths.pairingPIN`, issue 0101). A server without it answers those
    /// routes 404.
    public static let pairingPIN = "pairing.pin"
}

extension ServerInfo {
    /// Whether `capabilities` lists `capability`.
    public func offers(_ capability: String) -> Bool { capabilities?.contains(capability) ?? false }
}

public struct ServerInfo: Codable, Sendable, Equatable {
    public var name: String
    public var serverVersion: String
    public var protocolMin: Int
    public var protocolMax: Int
    /// The server's pinned public-key hash, hex. See `KeyPin`. Also its lasting id: it stays the
    /// same across restarts and hand-offs for as long as the server keeps its key. Empty from a
    /// local tier whose host serves no paired-device API (it has no key).
    public var keyHash: String
    /// Set when the server is bound to an owner's account: every request but this one needs a
    /// bearer token meeting these requirements. Nil (or missing) when it isn't.
    public var account: AccountRequirements?
    /// What the server runs on; nil from older servers.
    public var platform: ServerPlatform?
    /// The data services the server offers, each `name/major` with an optional `+dialect`
    /// (`host/1`, `logs/1+macos`; parsed by `dataCapabilities`), and the features in
    /// `ServerCapability`, which have no `/`. The same for every device. Nil from older servers.
    /// Clients ignore names they don't know.
    public var capabilities: [String]?
    /// A random id made each time the server starts, kept across exec hand-offs (issue 0025): a
    /// client that sees it change knows the server restarted, and that terminals it had running
    /// are now `lost`. Not `DataHello.epoch`, which changes at a hand-off too. Nil from older
    /// servers (`ServerCapability.serverInstanceID`).
    public var instanceID: String?
    /// Which of the machine's named servers this is (`prod`, `beta`, any `BelfryInstance` tag;
    /// issue 0096), so a client can show "cameron (beta)" and keep a host's servers apart. A label,
    /// never trust: the `KeyPin` is the server's identity. Nil from older servers
    /// (`ServerCapability.serverInstance`). Not `instanceID`, which is one start's id.
    public var instance: String?

    public init(name: String, serverVersion: String, protocolRange: ClosedRange<Int> = BelfryProtocolVersion.supported,
                keyHash: String, account: AccountRequirements? = nil, platform: ServerPlatform? = nil, capabilities: [String]? = nil,
                instanceID: String? = nil, instance: String? = nil) {
        self.instanceID = instanceID
        self.instance = instance
        self.name = name
        self.serverVersion = serverVersion
        self.protocolMin = protocolRange.lowerBound
        self.protocolMax = protocolRange.upperBound
        self.keyHash = keyHash
        self.account = account
        self.platform = platform
        self.capabilities = capabilities
    }

    public var protocolRange: ClosedRange<Int> { protocolMin...max(protocolMin, protocolMax) }

    /// A new random `instanceID`.
    public static func makeInstanceID() -> String { UUID().uuidString.lowercased() }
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
    /// What this device has used of its create limits; nil from servers older than limits.
    public var usage: TerminalUsage?

    public init(deviceName: String, keyHash: String, permissions: [String], usage: TerminalUsage? = nil) {
        self.deviceName = deviceName
        self.keyHash = keyHash
        self.permissions = permissions
        self.usage = usage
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

/// The device that created a terminal through Belfry. Superseded by `TerminalCreator`; kept so
/// `TerminalInfo.owner` still reads (and is still written on the wire) for device creators.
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
    /// Who controls it, in the form `creator` takes: `.device` with the controlling device's key
    /// hash, or `.local` with a local client's name. Set and cleared with `controller`; nil when
    /// detached, when the server's own user controls it, or from servers older than it. A client
    /// compares it with its own identity (`isControlled(byDevice:)`) to recognise its own control.
    public var controlledBy: TerminalCreator?
    public var observerCount: Int
    public var state: TerminalState
    /// Who created it; nil when unknown (the server's own user).
    public var creator: TerminalCreator?
    public var labels: [String: String]
    public var kind: TerminalKind
    public var controllerPolicy: ControllerPolicy
    public var attention: TerminalAttention
    public var status: TerminalStatus?
    /// As the creator declared it at create; `interactive` when missing.
    public var purpose: TerminalPurpose
    /// When any client, local or remote, last sent input; nil when none has (or from older servers).
    public var lastInputAt: Date?
    /// When `attention` last changed; nil when it never has (or from older servers).
    public var lastAttentionAt: Date?
    /// The PTY's foreground process group (its leader's pid), kept current while it runs; nil when
    /// unknown (or from older servers). `workingDirectory` follows that process.
    public var foregroundPid: Int32?

    public init(id: String, title: String, workingDirectory: String? = nil, command: String? = nil,
                pid: Int32? = nil, createdAt: Date, lastOutputAt: Date? = nil, columns: Int, rows: Int,
                pixelWidth: Int = 0, pixelHeight: Int = 0, controller: String? = nil, controlledBy: TerminalCreator? = nil, observerCount: Int = 0, state: TerminalState = .running,
                creator: TerminalCreator? = nil, labels: [String: String] = [:], kind: TerminalKind = .terminal,
                controllerPolicy: ControllerPolicy = .any, attention: TerminalAttention = .none, status: TerminalStatus? = nil,
                purpose: TerminalPurpose = .interactive, lastInputAt: Date? = nil, lastAttentionAt: Date? = nil,
                foregroundPid: Int32? = nil) {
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
        self.controlledBy = controlledBy
        self.observerCount = observerCount
        self.state = state
        self.creator = creator
        self.labels = labels
        self.kind = kind
        self.controllerPolicy = controllerPolicy
        self.attention = attention
        self.status = status
        self.purpose = purpose
        self.lastInputAt = lastInputAt
        self.lastAttentionAt = lastAttentionAt
        self.foregroundPid = foregroundPid
    }

    /// The device creator as a `TerminalOwner`; nil for local or unknown creators.
    @available(*, deprecated, message: "Use creator")
    public var owner: TerminalOwner? {
        legacyOwner
    }

    var legacyOwner: TerminalOwner? {
        if case .device(let name, let keyHash) = creator { TerminalOwner(deviceName: name, keyHash: keyHash) } else { nil }
    }

    /// Whether the paired device with `keyHash` (its `DeviceInfo.keyHash`) controls it.
    public func isControlled(byDevice keyHash: String) -> Bool {
        controlledBy?.keyHash == keyHash
    }

    /// Whether the local client named `client` controls it.
    public func isControlled(byLocalClient client: String) -> Bool {
        controlledBy?.localClient == client
    }

    /// The attention and status a `status` frame carries.
    public var statusReport: TerminalStatusReport {
        TerminalStatusReport(attention: attention, status: status)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, workingDirectory, command, pid, createdAt, lastOutputAt, columns, rows, pixelWidth, pixelHeight
        case controller, controlledBy, observerCount, state, creator, owner, labels, kind, controllerPolicy, attention, status, purpose
        case lastInputAt, lastAttentionAt, foregroundPid
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        lastOutputAt = try c.decodeIfPresent(Date.self, forKey: .lastOutputAt)
        columns = try c.decode(Int.self, forKey: .columns)
        rows = try c.decode(Int.self, forKey: .rows)
        pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 0
        pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 0
        controller = try c.decodeIfPresent(String.self, forKey: .controller)
        controlledBy = try c.decodeIfPresent(TerminalCreator.self, forKey: .controlledBy)
        observerCount = try c.decodeIfPresent(Int.self, forKey: .observerCount) ?? 0
        state = try c.decode(TerminalState.self, forKey: .state)
        if let creator = try c.decodeIfPresent(TerminalCreator.self, forKey: .creator) {
            self.creator = creator
        } else {
            creator = try c.decodeIfPresent(TerminalOwner.self, forKey: .owner).map { .device(name: $0.deviceName, keyHash: $0.keyHash) }
        }
        labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        kind = try c.decodeIfPresent(TerminalKind.self, forKey: .kind) ?? .terminal
        controllerPolicy = try c.decodeIfPresent(ControllerPolicy.self, forKey: .controllerPolicy) ?? .any
        attention = try c.decodeIfPresent(TerminalAttention.self, forKey: .attention) ?? .none
        status = try c.decodeIfPresent(TerminalStatus.self, forKey: .status)
        purpose = try c.decodeIfPresent(TerminalPurpose.self, forKey: .purpose) ?? .interactive
        lastInputAt = try c.decodeIfPresent(Date.self, forKey: .lastInputAt)
        lastAttentionAt = try c.decodeIfPresent(Date.self, forKey: .lastAttentionAt)
        foregroundPid = try c.decodeIfPresent(Int32.self, forKey: .foregroundPid)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
        try c.encodeIfPresent(command, forKey: .command)
        try c.encodeIfPresent(pid, forKey: .pid)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(lastOutputAt, forKey: .lastOutputAt)
        try c.encode(columns, forKey: .columns)
        try c.encode(rows, forKey: .rows)
        try c.encode(pixelWidth, forKey: .pixelWidth)
        try c.encode(pixelHeight, forKey: .pixelHeight)
        try c.encodeIfPresent(controller, forKey: .controller)
        try c.encodeIfPresent(controlledBy, forKey: .controlledBy)
        try c.encode(observerCount, forKey: .observerCount)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(creator, forKey: .creator)
        // Written for clients built before `creator`; device creators only.
        try c.encodeIfPresent(legacyOwner, forKey: .owner)
        try c.encode(labels, forKey: .labels)
        try c.encode(kind, forKey: .kind)
        try c.encode(controllerPolicy, forKey: .controllerPolicy)
        try c.encode(attention, forKey: .attention)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encode(purpose, forKey: .purpose)
        try c.encodeIfPresent(lastInputAt, forKey: .lastInputAt)
        try c.encodeIfPresent(lastAttentionAt, forKey: .lastAttentionAt)
        try c.encodeIfPresent(foregroundPid, forKey: .foregroundPid)
    }
}

public struct CreateTerminalRequest: Codable, Sendable, Equatable {
    public var workingDirectory: String?
    public var command: String?
    public var columns: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// See `TerminalLabels` for the rules.
    public var labels: [String: String]
    public var kind: TerminalKind
    public var controllerPolicy: ControllerPolicy
    /// Which of the process's secrets go into its environment (`BelfryEnvironment`). The creator
    /// gets both in the response either way.
    public var exportSecrets: [SecretScope]
    /// Which limit the create counts against. Nil takes the server's default: `interactive` on
    /// the TLS API and in the browser, `agent` on the local tier.
    public var purpose: TerminalPurpose?

    public init(workingDirectory: String? = nil, command: String? = nil, columns: Int = 80, rows: Int = 24,
                pixelWidth: Int = 0, pixelHeight: Int = 0, labels: [String: String] = [:], kind: TerminalKind = .terminal,
                controllerPolicy: ControllerPolicy = .any, exportSecrets: [SecretScope] = [.status],
                purpose: TerminalPurpose? = nil) {
        self.workingDirectory = workingDirectory
        self.command = command
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.labels = labels
        self.kind = kind
        self.controllerPolicy = controllerPolicy
        self.exportSecrets = exportSecrets
        self.purpose = purpose
    }

    private enum CodingKeys: String, CodingKey {
        case workingDirectory, command, columns, rows, pixelWidth, pixelHeight, labels, kind, controllerPolicy, exportSecrets, purpose
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(workingDirectory: try c.decodeIfPresent(String.self, forKey: .workingDirectory),
                  command: try c.decodeIfPresent(String.self, forKey: .command),
                  columns: try c.decodeIfPresent(Int.self, forKey: .columns) ?? 80,
                  rows: try c.decodeIfPresent(Int.self, forKey: .rows) ?? 24,
                  pixelWidth: try c.decodeIfPresent(Int.self, forKey: .pixelWidth) ?? 0,
                  pixelHeight: try c.decodeIfPresent(Int.self, forKey: .pixelHeight) ?? 0,
                  labels: try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:],
                  kind: try c.decodeIfPresent(TerminalKind.self, forKey: .kind) ?? .terminal,
                  controllerPolicy: try c.decodeIfPresent(ControllerPolicy.self, forKey: .controllerPolicy) ?? .any,
                  exportSecrets: try c.decodeIfPresent([SecretScope].self, forKey: .exportSecrets) ?? [.status],
                  purpose: try c.decodeIfPresent(TerminalPurpose.self, forKey: .purpose))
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
