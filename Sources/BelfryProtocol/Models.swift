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
    /// GET takes repeated `label=key=value` and `tag=name` filters and one `client=name`, all
    /// ANDed (`TerminalFilter`).
    public static let terminals = "/v1/terminals"
    /// WebSocket; query `terminal=<id>&role=controller|observer`, and `ifUncontrolled=1` with
    /// `role=controller` to take control only when nobody else holds it (else close 4002,
    /// `BelfryCloseCode.controlled`). The caller's own control (`TerminalInfo.controlledBy`) counts
    /// as free: the call takes it and demotes the earlier stream.
    public static let stream = "/v1/stream"
    /// The `/v1/stream` query item that makes a controller attach conditional.
    public static let ifUncontrolled = "ifUncontrolled"
    /// The `/v1/stream` query item naming the controller stream (`ControllerStreamName`, issue
    /// 0243), shown as `TerminalInfo.controllerStream` while it controls. With `ifUncontrolled=1`,
    /// control held by another named stream of the caller's own key (or local client name) refuses
    /// with 4002 unless `replaces` names that stream. Not a UUID: `error` frame and 1008. Ignored on
    /// observers.
    public static let streamName = "stream"
    /// The `/v1/stream` query item naming the stream this attach replaces (`ControllerStreamName`,
    /// issue 0243); needs `stream`. Ignored on observers.
    public static let replaces = "replaces"
    /// The `/v1/stream` query item with the client's last-seen output offset (decimal bytes,
    /// `StreamReplayRequest`): the stream opens with a `.replayPosition` frame saying whether the
    /// replay covers everything since then. Past the terminal's output: an `error` frame and 1008.
    public static let since = "since"
    /// With `since`, `resume=1` replays only the output after `since` when it is all still buffered.
    public static let resume = "resume"
    /// The `/v1/stream` query item with the client-request tokens a controller accepts,
    /// comma-separated (`accept=open/1`, `ClientAdvertisement`, issue 0168). Ignored on observers.
    public static let accept = "accept"
    /// The `/v1/stream` query item with the client's self-reported name and version
    /// (`app=Batty/1.7.0`), shown in an `unsupported` answer (issue 0168).
    public static let app = "app"
    /// GET: the calling device as the server sees it, with its permissions (`DeviceInfo`).
    public static let device = "/v1/device"

    /// POST `TerminalStatusRequest`, answered with `TerminalStatusResponse` (issue 0097).
    public static let terminalStatus = "/v1/terminals/status"

    /// POST `BatchCreateTerminalsRequest`, answered with `201 BatchCreateTerminalsResponse` (issue
    /// 0185). A server without `ServerCapability.terminalsBatch` answers it 404.
    public static let terminalsBatch = "/v1/terminals/batch"

    /// GET answers `TerminalRecordStatus` (issue 0097); DELETE ends the terminal.
    public static func terminal(_ id: String) -> String { "\(terminals)/\(id)" }
    /// POST: drop an exited terminal's record once the client has shown it.
    public static func forget(_ id: String) -> String { "\(terminals)/\(id)/forget" }
    /// GET with `TerminalOutputRequest.query`: recent output without attaching.
    public static func output(_ id: String) -> String { "\(terminals)/\(id)/output" }
    /// GET answers `ClientRequestState` (issue 0214): who controls the terminal for client
    /// requests and its last few requests, never a body. Whoever may see the terminal: every
    /// local client on the local tier, a device that `canSee` it on the device API.
    public static func requests(_ id: String) -> String { "\(terminals)/\(id)/requests" }
    /// PATCH `TerminalTagsRequest`, answered with `TerminalTagsResponse` (issue 0109). Needs the
    /// same permission as controlling the terminal: on the device API, the creating device with
    /// `controlOwn`.
    public static func tags(_ id: String) -> String { "\(terminals)/\(id)/tags" }
    /// PATCH `TerminalDescriptionRequest`, answered with `TerminalDescriptionResponse` (issue
    /// 0110). The same permission as the tags PATCH; running terminals only (409 once ended).
    public static func description(_ id: String) -> String { "\(terminals)/\(id)/description" }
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
    /// Every attach puts the client into the terminal's input modes as they were where its replay
    /// starts (issue 0192): in `ReplayPosition.restore` for a client that sent `since`, else in
    /// the first `.replay` frame. A server without it replays raw output only.
    public static let streamModes = "stream.modes"
    /// A controller's attach gets an `.inputProgress` frame after `.replayEnd` (issue 0192).
    public static let streamInputProgress = "stream.inputProgress"
    /// Every attached stream but the new controller's gets a `.control` frame when the
    /// terminal's controller is set, replaced or goes away (issue 0194).
    public static let streamControl = "stream.control"
    /// `/v1/stream` takes `stream=` and `replaces=` (`BelfryPaths.streamName`, issue 0243): the
    /// controller's stream name is shown as `TerminalInfo.controllerStream` and in `.control`
    /// frames, and `ifUncontrolled=1` refuses control held by another named stream of the same
    /// key. A server without it ignores both.
    public static let streamControllerStream = "stream.controllerStream"
    /// `logs/1` `show` honours `LogShowParams.until`. Listed only alongside a `logs/1` entry.
    public static let logsShowUntil = "logs.showUntil"
    /// The server remembers where it already has access (issue 0273): without `touch`, `files/1`
    /// `stat` and `list` and `git/1` `status` on any path, `/Volumes` and the home folders
    /// included, never raise a privacy prompt, also through symlinks and `..`. When it can't tell,
    /// they answer `needsPermissionOnServer` or `accessUnknown`. So a client needs no check of its
    /// own. macOS servers only.
    public static let pathsJudgesAccess = "paths.judgesAccess"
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
    /// Terminals carry `TerminalInfo.tags`: set at create (`CreateTerminalRequest.tags`), changed
    /// with `PATCH /v1/terminals/{id}/tags` (`BelfryPaths.tags`), filtered with `?tag=`, sent in
    /// `TerminalMetadata.tags` and kept in records (issue 0109). A server without it ignores
    /// create tags and answers the PATCH 404.
    public static let terminalTags = "terminals.tags"
    /// Terminals carry `TerminalInfo.client`: the creating app's self-declared name
    /// (`CreateTerminalRequest.client`, or a local creator's name), filtered with `?client=`
    /// (issue 0109). A server without it ignores the create's `client`.
    public static let terminalClient = "terminals.client"
    /// Terminals carry `TerminalInfo.description`: set at create
    /// (`CreateTerminalRequest.description`), changed or cleared with
    /// `PATCH /v1/terminals/{id}/description` (`BelfryPaths.description`), sent in a `metadata`
    /// frame (`TerminalMetadata.description` / `descriptionCleared`) and kept in records (issue
    /// 0110). A server without it ignores the create's `description` and answers the PATCH 404.
    public static let terminalDescription = "terminals.description"
    /// Ended terminals carry `TerminalInfo.endedAt` (issue 0258).
    public static let terminalsEndedAt = "terminals.endedAt"
    /// Terminals carry `TerminalInfo.number`, and their shells `BELFRY_TERMINAL_NUMBER` (issue 0143).
    public static let terminalNumbers = "terminals.numbers"
    /// A local client can end a terminal's controller stream (`BelfryLocalPaths.release`), which
    /// closes it with 4003 (`BelfryCloseCode.detached`): `belfry disconnect` (issue 0143).
    public static let terminalRelease = "terminals.release"
    /// A process can ask the client in control of its terminal to open an http or https link
    /// (`BelfryLocalPaths.open`, `ClientRequestToken.open`, issue 0168). A controller lists the
    /// same token in its attach (`BelfryPaths.accept`) to be sent such requests.
    public static let openLink = ClientRequestToken.open
    /// A process can send a request of a kind the client defines (`batty/1`) to the client in
    /// control of its terminal, and ask what that client accepts (`BelfryLocalPaths.request`,
    /// `BelfryLocalPaths.controller`, issue 0187). A server without it answers both 404.
    public static let clientRequests = "client.requests"
    /// The document store (issue 0182): `documents/1` on `/v1/connect` and
    /// `BelfryLocalPaths.documents` on the local tier, within `ServerInfo.documentLimits`. A
    /// server without it answers the local routes 404 with no `code`.
    public static let documents = "documents"
    /// `POST /v1/terminals/batch` (`BelfryPaths.terminalsBatch`, issue 0185) on the device API
    /// and the local tier: up to 16 creates for one create-rate token. A server without it
    /// answers the route 404.
    public static let terminalsBatch = "terminals.batch"
    /// `CreateTerminalRequest.input` is typed into the new terminal once its shell is ready
    /// (issue 0185). A server without it ignores `input`; one whose provider can't type input
    /// refuses a create that sends it with `409 conflict`.
    public static let terminalsInput = "terminals.input"
    /// `CreateTerminalRequest.input` waits for the shell's line editor (it turns bracketed paste
    /// on) and goes a line at a time as a bracketed paste and a carriage return (issue 0242), so
    /// tabs are not completed and a long line is not cut. A shell that never turns bracketed paste
    /// on gets keystrokes only when that is safe (`InputNotTyped.problem(with:)`); otherwise the
    /// input is left untyped and `TerminalInfo.inputNotTyped` says why. Listed with
    /// `terminalsInput`.
    public static let terminalsInputPaste = "terminals.input.paste"
    /// The local tier creates a terminal as the device that created the caller's terminal
    /// (`LocalCreateRequest.asParent`, issue 0208): `belfry create --as-parent`. The new
    /// terminal's `creator` is that device, its `client` the caller's own name, and
    /// `TerminalInfo.parent` the parent's id. A server without it ignores `asParent` and creates
    /// a local terminal, so a client checks for it first. Listed on the local tier only.
    public static let localCreateAsParent = "local.createAsParent"
    /// Creates take a `requestID` (`CreateTerminalRequest.requestID`,
    /// `LocalCreateRequest.requestID`, `BatchCreateTerminalsRequest.requestID`; issue 0226): a
    /// repeat from the same caller within 10 minutes answers the first create's answer and starts
    /// nothing, so a create whose answer was lost can be repeated. A server without it ignores the
    /// field and starts a second terminal, so a client checks for it before repeating.
    public static let terminalsCreateOnce = "terminals.createOnce"
    /// A test server (`belfry-host test-server`) can be handed off and keeps its key, pairings and
    /// port; `--fail-next-handoff` makes the next image fail once and `--resume` takes the
    /// terminals back (issue 0238). Listed in the test server's ready line (`capabilities`), not
    /// in `ServerInfo`.
    public static let testServerHandoff = "testServer.handoff"
    /// A test server can be stopped and started again on its home (`test-server --restart HOME`,
    /// issue 0255): the same key, pairings, port and data, none of its terminals, as after a real
    /// restart. Listed in the test server's ready line, not in `ServerInfo`.
    public static let testServerRestart = "testServer.restart"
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
    /// The caps of the document store (issue 0182), when the server keeps one.
    public var documentLimits: DocumentLimits?
    /// How much of each terminal's newest output the server keeps for replay (issue 0192): a
    /// `since` more than this far behind the terminal's output comes back `truncated`. Nil from
    /// older servers and providers that don't say.
    public var outputKeptBytes: Int?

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
    /// (observe terminals the server's own user opened), `mcp`, `logs`, `controlOthers` (with
    /// `controlOwn`: see, control, end and forget terminals other devices or the server's own
    /// user opened, except another creator's `creatorOnly` processes). Ignore names you don't know.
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

public enum TerminalRole: BelfryOpenEnum {
    /// Sends input and sets the PTY size. One per terminal.
    case controller
    /// Read-only; receives output and the controller's grid size.
    case observer
    /// A role this build doesn't know, from a newer peer; treated as `observer` (read-only). A
    /// `role` frame with one is skipped (`StreamFrame.DecodeError.malformed`).
    case unknown(String)

    public static let allCases: [TerminalRole] = [.controller, .observer]

    public var rawValue: String {
        switch self {
        case .controller: "controller"
        case .observer: "observer"
        case .unknown(let value): value
        }
    }
}

/// JSON `{"running":{}}` or `{"exited":{"code":N}}`. A state this build doesn't know decodes as
/// `unknown` with its key, and encodes back as `{"<key>":{}}`.
public enum TerminalState: Codable, Sendable, Equatable {
    case running
    case exited(code: Int32)
    /// A state this build doesn't know, from a newer peer: neither running nor known to have
    /// exited.
    case unknown(String)

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private enum ExitedKeys: String, CodingKey { case code }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard let key = container.allKeys.first, container.allKeys.count == 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "a terminal state has exactly one key"))
        }
        switch key.stringValue {
        case "running":
            self = .running
        case "exited":
            let exited = try container.nestedContainer(keyedBy: ExitedKeys.self, forKey: key)
            self = .exited(code: try exited.decode(Int32.self, forKey: .code))
        case let other:
            self = .unknown(other)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .running:
            _ = container.nestedContainer(keyedBy: ExitedKeys.self, forKey: Key(stringValue: "running"))
        case .exited(let code):
            var exited = container.nestedContainer(keyedBy: ExitedKeys.self, forKey: Key(stringValue: "exited"))
            try exited.encode(code, forKey: .code)
        case .unknown(let name):
            _ = container.nestedContainer(keyedBy: ExitedKeys.self, forKey: Key(stringValue: name))
        }
    }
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
    /// The name the controlling stream gave itself (`stream=` on `/v1/stream`,
    /// `ControllerStreamName`, issue 0243). Set and cleared with `controlledBy`; nil when the
    /// controller gave none, and from older servers.
    public var controllerStream: String?
    public var observerCount: Int
    public var state: TerminalState
    /// Who created it; nil when unknown (the server's own user).
    public var creator: TerminalCreator?
    /// The app that created it (`batty`, `agora`): a local creator's client name, or the name a
    /// device declared at create (`CreateTerminalRequest.client`). Self-declared, so a label for
    /// grouping, never a credential. Nil when none was given (or from older servers).
    public var client: String?
    public var labels: [String: String]
    /// Unique and sorted (`TerminalTags`); empty from older servers.
    public var tags: [String]
    /// What the terminal is for, as its creator or a controlling client wrote it
    /// (`TerminalDescription`); shown in place of `title` when set. Nil when none was given (or
    /// from older servers).
    public var description: String?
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
    /// When the last controller detached (issue 0111): nil while a client controls it, when none
    /// ever has, or from older servers. Observers coming and going don't change it.
    public var lastControlledAt: Date?
    /// Who that last controller was (issue 0186), in the form `controlledBy` takes: set when a
    /// controller detaches (a hand-off included) and kept while another controls it, in records
    /// and across hand-offs. Nil when none ever has, for the server's own user, and from older
    /// servers.
    public var lastControlledBy: TerminalCreator?
    /// `controllerStream` of that last controller (issue 0243), set and kept with
    /// `lastControlledBy`; nil when it gave none, and from older servers.
    public var lastControllerStream: String?
    /// A small number the server gave it at create (issue 0143), the lowest one no terminal it
    /// still lists holds, so people can say `belfry control 2`. Fixed for the terminal's life;
    /// freed once it is forgotten or evicted. Nil from servers without
    /// `ServerCapability.terminalNumbers`.
    public var number: Int?
    /// The terminal it was created from with `LocalCreateRequest.asParent` (issue 0208), so a
    /// client can group it under that terminal. Fixed for the terminal's life, kept after the
    /// parent ends, in records and across hand-offs. Nil for any other terminal and from older
    /// servers.
    public var parent: String?
    /// The absolute path of the program the server exec'd (issue 0222), as spawned: argv[0]
    /// resolved on `PATH`, or the shell for a shell create. Set by the server, never by a client,
    /// so a client can show what really runs where `command` is the creator's display choice.
    /// Never the arguments. Cleaned with `TerminalInfo.cleanExecutable(_:)`. Nil from older
    /// servers and providers that don't know it.
    public var executable: String?
    /// The create's `input` (or what was left of it) that the server didn't type (issue 0242):
    /// the shell never turned bracketed paste on, and the text wasn't safe to type as keystrokes
    /// (`InputNotTyped.reason`). Set once, kept while the terminal is listed and across
    /// hand-offs. Nil when the input was typed, when there was none, and from older servers.
    public var inputNotTyped: InputNotTyped?
    /// When its process ended (issue 0258), the same time as `TerminalRecord.endedAt`; kept
    /// across hand-offs. The time of the hand-off for one that ended under a server too old to
    /// record it. Nil while it runs, and from servers without
    /// `ServerCapability.terminalsEndedAt`: `state` says whether it ended.
    public var endedAt: Date?

    /// At most this many bytes of UTF-8 in `executable`.
    public static let maxExecutableBytes = 1024

    /// `path` without control or line-break characters, cut to `maxExecutableBytes` on a
    /// character boundary; nil when nothing is left.
    public static func cleanExecutable(_ path: String?) -> String? {
        guard let path else { return nil }
        var kept = String.UnicodeScalarView()
        var bytes = 0
        for scalar in path.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            default: break
            }
            let size = String(scalar).utf8.count
            guard bytes + size <= maxExecutableBytes else { break }
            bytes += size
            kept.append(scalar)
        }
        return kept.isEmpty ? nil : String(kept)
    }

    public init(id: String, title: String, workingDirectory: String? = nil, command: String? = nil,
                pid: Int32? = nil, createdAt: Date, lastOutputAt: Date? = nil, columns: Int, rows: Int,
                pixelWidth: Int = 0, pixelHeight: Int = 0, controller: String? = nil, controlledBy: TerminalCreator? = nil, observerCount: Int = 0, state: TerminalState = .running,
                creator: TerminalCreator? = nil, client: String? = nil, labels: [String: String] = [:], tags: [String] = [],
                description: String? = nil, kind: TerminalKind = .terminal,
                controllerPolicy: ControllerPolicy = .any, attention: TerminalAttention = .none, status: TerminalStatus? = nil,
                purpose: TerminalPurpose = .interactive, lastInputAt: Date? = nil, lastAttentionAt: Date? = nil,
                foregroundPid: Int32? = nil, lastControlledAt: Date? = nil, number: Int? = nil,
                lastControlledBy: TerminalCreator? = nil, parent: String? = nil, executable: String? = nil,
                controllerStream: String? = nil, lastControllerStream: String? = nil, inputNotTyped: InputNotTyped? = nil,
                endedAt: Date? = nil) {
        self.endedAt = endedAt
        self.executable = executable
        self.inputNotTyped = inputNotTyped
        self.controllerStream = controllerStream
        self.lastControllerStream = lastControllerStream
        self.lastControlledAt = lastControlledAt
        self.lastControlledBy = lastControlledBy
        self.number = number
        self.parent = parent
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
        self.client = client
        self.labels = labels
        self.tags = tags
        self.description = description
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
        case lastInputAt, lastAttentionAt, foregroundPid, client, tags, description, lastControlledAt, number, lastControlledBy
        case parent, executable, controllerStream, lastControllerStream, inputNotTyped, endedAt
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
        client = try c.decodeIfPresent(String.self, forKey: .client)
        labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        description = try c.decodeIfPresent(String.self, forKey: .description)
        kind = try c.decodeIfPresent(TerminalKind.self, forKey: .kind) ?? .terminal
        controllerPolicy = try c.decodeIfPresent(ControllerPolicy.self, forKey: .controllerPolicy) ?? .any
        attention = try c.decodeIfPresent(TerminalAttention.self, forKey: .attention) ?? .none
        status = try c.decodeIfPresent(TerminalStatus.self, forKey: .status)
        purpose = try c.decodeIfPresent(TerminalPurpose.self, forKey: .purpose) ?? .interactive
        lastInputAt = try c.decodeIfPresent(Date.self, forKey: .lastInputAt)
        lastAttentionAt = try c.decodeIfPresent(Date.self, forKey: .lastAttentionAt)
        foregroundPid = try c.decodeIfPresent(Int32.self, forKey: .foregroundPid)
        lastControlledAt = try c.decodeIfPresent(Date.self, forKey: .lastControlledAt)
        lastControlledBy = try c.decodeIfPresent(TerminalCreator.self, forKey: .lastControlledBy)
        number = try c.decodeIfPresent(Int.self, forKey: .number)
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        executable = try c.decodeIfPresent(String.self, forKey: .executable)
        controllerStream = try c.decodeIfPresent(String.self, forKey: .controllerStream)
        lastControllerStream = try c.decodeIfPresent(String.self, forKey: .lastControllerStream)
        inputNotTyped = try c.decodeIfPresent(InputNotTyped.self, forKey: .inputNotTyped)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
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
        try c.encodeIfPresent(client, forKey: .client)
        try c.encode(labels, forKey: .labels)
        try c.encode(tags, forKey: .tags)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(kind, forKey: .kind)
        try c.encode(controllerPolicy, forKey: .controllerPolicy)
        try c.encode(attention, forKey: .attention)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encode(purpose, forKey: .purpose)
        try c.encodeIfPresent(lastInputAt, forKey: .lastInputAt)
        try c.encodeIfPresent(lastAttentionAt, forKey: .lastAttentionAt)
        try c.encodeIfPresent(foregroundPid, forKey: .foregroundPid)
        try c.encodeIfPresent(lastControlledAt, forKey: .lastControlledAt)
        try c.encodeIfPresent(lastControlledBy, forKey: .lastControlledBy)
        try c.encodeIfPresent(number, forKey: .number)
        try c.encodeIfPresent(parent, forKey: .parent)
        try c.encodeIfPresent(executable, forKey: .executable)
        try c.encodeIfPresent(controllerStream, forKey: .controllerStream)
        try c.encodeIfPresent(lastControllerStream, forKey: .lastControllerStream)
        try c.encodeIfPresent(inputNotTyped, forKey: .inputNotTyped)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
    }
}

/// A create's `input` the server left untyped (issue 0242), as `TerminalInfo.inputNotTyped`, a
/// `metadata` frame and `RunSlot.inputNotTyped` show it. Typing waits for the shell to turn
/// bracketed paste on; a shell that never does gets the text as keystrokes only when that is
/// safe (`InputNotTyped.problem(with:)`), and otherwise nothing.
public struct InputNotTyped: Codable, Sendable, Hashable {
    /// Why: one of `Reason`; a client treats one it doesn't know as "not typed".
    public var reason: String
    /// The UTF-8 bytes left untyped.
    public var bytes: Int

    public init(reason: String, bytes: Int) {
        self.reason = reason
        self.bytes = bytes
    }

    public enum Reason {
        /// A tab, which a line editor reading keystrokes would take as completion.
        public static let tab = "tab"
        /// Another control character (below 0x20 except `\n` and `\r`, or DEL 0x7F): a key such
        /// as ^C, ^D, ^U or ESC would act rather than be typed.
        public static let controlCharacter = "controlCharacter"
        /// More than `maxKeystrokeBytes` in all: a terminal not yet reading keeps only about
        /// 1,024 unread bytes (macOS), so the rest could be lost or cut.
        public static let tooLong = "tooLong"
    }

    /// The most input typed as keystrokes, counting every byte including line ends.
    public static let maxKeystrokeBytes = 1000

    /// Why `input` can't be typed as keystrokes, or nil when it can: a tab first, then another
    /// control character, then the length.
    public static func problem(with input: some Collection<UInt8>) -> String? {
        if input.contains(0x09) { return Reason.tab }
        if input.contains(where: { ($0 < 0x20 && $0 != 0x0A && $0 != 0x0D) || $0 == 0x7F }) { return Reason.controlCharacter }
        if input.count > maxKeystrokeBytes { return Reason.tooLong }
        return nil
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
    /// The creating app's name (`batty`, `agora`), shown as `TerminalInfo.client`; the local
    /// client name rules (`TerminalCreator.isValidLocalClient`). Self-declared: a label, not a
    /// credential. On the local tier the caller's `Belfry-Client` name is used instead.
    public var client: String?
    /// See `TerminalTags` for the rules; repeats are dropped.
    public var tags: [String]
    /// See `TerminalDescription` for the rules (issue 0110).
    public var description: String?
    /// UTF-8 text the server writes to the PTY once, as if typed, when the shell is ready (issue
    /// 0185). With `ServerCapability.terminalsInputPaste`, each line goes as a bracketed paste
    /// and a carriage return once the shell's line editor reads (issue 0242); when the shell never
    /// turns bracketed paste on, as keystrokes if `InputNotTyped.problem(with:)` finds nothing,
    /// else not at all (`TerminalInfo.inputNotTyped`). Never run in place of the shell,
    /// and never logged. 1 to `maxInputBytes` bytes; include the newline to run it. Needs
    /// `ServerCapability.terminalsInput`.
    public var input: String?
    /// Makes the create safe to repeat (issue 0226, `CreateRequestID`): a repeat from the same
    /// caller within 10 minutes answers the first create's answer and starts nothing. Needs
    /// `ServerCapability.terminalsCreateOnce`; an older server ignores it. Not allowed on a batch's
    /// items: `BatchCreateTerminalsRequest.requestID` covers the whole batch.
    public var requestID: String?

    public static let maxInputBytes = 8192

    public init(workingDirectory: String? = nil, command: String? = nil, columns: Int = 80, rows: Int = 24,
                pixelWidth: Int = 0, pixelHeight: Int = 0, labels: [String: String] = [:], kind: TerminalKind = .terminal,
                controllerPolicy: ControllerPolicy = .any, exportSecrets: [SecretScope] = [.status],
                purpose: TerminalPurpose? = nil, client: String? = nil, tags: [String] = [], description: String? = nil,
                input: String? = nil, requestID: String? = nil) {
        self.input = input
        self.requestID = requestID
        self.client = client
        self.tags = tags
        self.description = description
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
        case client, tags, description, input, requestID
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
                  kind: try c.decodeKnownIfPresent(TerminalKind.self, forKey: .kind) ?? .terminal,
                  controllerPolicy: try c.decodeKnownIfPresent(ControllerPolicy.self, forKey: .controllerPolicy) ?? .any,
                  exportSecrets: try c.decodeKnownIfPresent([SecretScope].self, forKey: .exportSecrets) ?? [.status],
                  purpose: try c.decodeIfPresent(TerminalPurpose.self, forKey: .purpose),
                  client: try c.decodeIfPresent(String.self, forKey: .client),
                  tags: try c.decodeIfPresent([String].self, forKey: .tags) ?? [],
                  description: try c.decodeIfPresent(String.self, forKey: .description),
                  input: try c.decodeIfPresent(String.self, forKey: .input),
                  requestID: try c.decodeIfPresent(String.self, forKey: .requestID))
    }

    /// Why `input` is invalid, or nil.
    public var inputProblem: String? {
        guard let input else { return nil }
        let count = input.utf8.count
        return (1...Self.maxInputBytes).contains(count) ? nil : "input must be 1 to \(Self.maxInputBytes) bytes"
    }

    /// Why the client and tags are invalid, or nil.
    public var clientAndTagsProblem: String? {
        if let client, !TerminalCreator.isValidLocalClient(client) {
            return "client \(client.debugDescription) must be 1 to \(TerminalLabels.maxKeyBytes) bytes of [a-z0-9._-]"
        }
        return TerminalTags.problem(with: tags)
    }
}

/// `PATCH /v1/terminals/{id}/tags` and the local tier's `PATCH /v1/local/terminals/{id}/tags`:
/// removes, then adds; the result must still follow `TerminalTags`.
public struct TerminalTagsRequest: Codable, Sendable, Equatable {
    public var add: [String]
    public var remove: [String]

    public init(add: [String] = [], remove: [String] = []) {
        self.add = add
        self.remove = remove
    }

    private enum CodingKeys: String, CodingKey { case add, remove }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        add = try c.decodeIfPresent([String].self, forKey: .add) ?? []
        remove = try c.decodeIfPresent([String].self, forKey: .remove) ?? []
    }
}

/// The terminal's full tag set after a change.
public struct TerminalTagsResponse: Codable, Sendable, Equatable {
    public var tags: [String]

    public init(tags: [String]) {
        self.tags = tags
    }
}

/// `PATCH /v1/terminals/{id}/description` and the local tier's
/// `PATCH /v1/local/terminals/{id}/description` (issue 0110): `{"description": "..."}` sets it,
/// `{"description": null}` clears it. The key is required, so an empty body never clears.
public struct TerminalDescriptionRequest: Codable, Sendable, Equatable {
    public var description: String?

    public init(description: String?) {
        self.description = description
    }

    private enum CodingKeys: String, CodingKey { case description }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.description) else {
            throw DecodingError.keyNotFound(CodingKeys.description,
                                            .init(codingPath: c.codingPath, debugDescription: "description is required (null clears)"))
        }
        description = try c.decodeIfPresent(String.self, forKey: .description)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(description, forKey: .description)
    }
}

/// The terminal's description after a change: `{"description": "..."}`, or
/// `{"description": null}` when cleared.
public struct TerminalDescriptionResponse: Codable, Sendable, Equatable {
    public var description: String?

    public init(description: String?) {
        self.description = description
    }

    private enum CodingKeys: String, CodingKey { case description }

    public init(from decoder: any Decoder) throws {
        description = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .description)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(description, forKey: .description)
    }
}

/// The filters `GET /v1/terminals` takes, ANDed: `label=key=value` (repeatable), `tag=name`
/// (repeatable) and `client=name`.
public struct TerminalFilter: Sendable, Equatable {
    public var labels: [String: String]
    public var tags: [String]
    public var client: String?

    public init(labels: [String: String] = [:], tags: [String] = [], client: String? = nil) {
        self.labels = labels
        self.tags = tags
        self.client = client
    }

    public var isEmpty: Bool { labels.isEmpty && tags.isEmpty && client == nil }

    public func matches(_ terminal: TerminalInfo) -> Bool {
        TerminalLabels.matches(terminal.labels, labels) && TerminalTags.matches(terminal.tags, tags)
            && (client == nil || terminal.client == client)
    }

    /// The query string's items, unescaped (`key`, `value`), in a stable order.
    public var queryItems: [(name: String, value: String)] {
        labels.sorted { $0.key < $1.key }.map { ("label", "\($0.key)=\($0.value)") }
            + TerminalTags.normalized(tags).map { ("tag", $0) }
            + (client.map { [("client", $0)] } ?? [])
    }

    /// Parses unescaped query items, ignoring names it doesn't know. Throws a message for a
    /// malformed label or tag, or a repeated `client`.
    public static func parse(_ items: [(String, String)]) throws(FilterError) -> TerminalFilter {
        var filter = TerminalFilter()
        for (name, value) in items {
            switch name {
            case "label":
                guard let pair = TerminalLabels.parse(value) else { throw FilterError(message: "label filters are key=value") }
                filter.labels[pair.key] = pair.value
            case "tag":
                guard TerminalTags.isValid(value) else { throw FilterError(message: "tag filters are 1 to 64 bytes of [a-z0-9._-]") }
                filter.tags.append(value)
            case "client":
                guard filter.client == nil else { throw FilterError(message: "one client filter at most") }
                filter.client = value
            default:
                continue
            }
        }
        return filter
    }

    public struct FilterError: Error, Sendable, Equatable {
        public var message: String
    }
}

/// An HTTP error body: `error` for people, `code` (a `BelfryErrorCode`) for programs. `code` is
/// nil from servers older than issue 0165; use `BelfryErrorCode.code(in:status:)` to fall back to
/// the status.
public struct ErrorBody: Codable, Sendable, Equatable {
    public var error: String
    public var code: String?
    /// A client request's 429 (issues 0168, 0187): `pending` (another request is waiting at that
    /// stage) or `rate` (too many in the minute).
    public var reason: String?

    public init(error: String, code: String? = nil, reason: String? = nil) {
        self.error = error
        self.code = code
        self.reason = reason
    }
}

/// The stable `code` in every HTTP error body (issue 0165), beside `error`, which is for people
/// and may be reworded. Match on these, never on `error`. Lowercase tokens; new ones may be added,
/// so treat one you don't know by its HTTP status.
public enum BelfryErrorCode {
    /// 400: the body, a query parameter, a label, tag or description is invalid.
    public static let invalidRequest = "invalid_request"
    /// 401: sign in (or sign in again) first.
    public static let unauthorized = "unauthorized"
    /// 404: no such terminal, or one this device may not see; no such route or record.
    public static let notFound = "not_found"
    /// 409 (403 in the browser UI): this device or client may not do this.
    public static let notPermitted = "not_permitted"
    /// 409: the terminal's state doesn't allow it (forgetting a running terminal, a busy pairing).
    public static let conflict = "conflict"
    /// 409: another client controls the terminal (`ifUncontrolled`).
    public static let controlled = "controlled"
    /// 400 or 409: a stream attach refused with a `StreamRefusal` reason.
    public static let refused = "refused"
    /// 409: a client request's caller isn't part of the terminal (issue 0187): it neither shares
    /// the shell's session nor descends from the shell.
    public static let notInTerminal = "not_in_terminal"
    /// 413: the request body is too large.
    public static let tooLarge = "too_large"
    /// 429: a terminal limit (`BelfryLimitRefusal.terminalLimit`).
    public static let limitReached = "limit_reached"
    /// 429: a rate limit (creates, pairing attempts); `Retry-After` says when to try again.
    public static let rateLimited = "rate_limited"
    /// 503: the provider is at its own ceiling (`BelfryLimitRefusal.atCapacity`).
    public static let atCapacity = "at_capacity"
    /// 503: the server can't answer yet (an account-bound server without its keys).
    public static let unavailable = "unavailable"
    /// 500: the process couldn't be started.
    public static let spawnFailed = "spawn_failed"
    /// 500: anything else that went wrong on the server.
    public static let `internal` = "internal"

    public static let all = [invalidRequest, unauthorized, notFound, notPermitted, conflict, controlled, notInTerminal, refused,
                             tooLarge, limitReached, rateLimited, atCapacity, unavailable, spawnFailed, `internal`]

    /// The code a server older than issue 0165 would have sent for `status`, from the status alone.
    public static func fallback(status: Int) -> String {
        switch status {
        case 400: invalidRequest
        case 401: unauthorized
        case 403: notPermitted
        case 404: notFound
        case 409: conflict
        case 413: tooLarge
        case 429: rateLimited
        case 503: unavailable
        default: `internal`
        }
    }

    /// The body's `code`, or the fallback for `status` when the body has none.
    public static func code(in body: Data, status: Int) -> String {
        (try? BelfryJSON.decoder().decode(CodeOnly.self, from: body))?.code ?? fallback(status: status)
    }

    private struct CodeOnly: Decodable {
        var code: String?
    }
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
