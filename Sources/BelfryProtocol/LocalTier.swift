// LocalTier.swift

import Foundation

/// Routes served only on the local tier's Unix listener (`BelfryLocalServer`), never on TCP. Streams use
/// the public `BelfryPaths.stream`; a secret travels in `BelfryHeaders.secret` and the caller's
/// self-declared name in `BelfryHeaders.client`.
public enum BelfryLocalPaths {
    /// POST `LocalCreateRequest`, answered with `CreatedTerminal`. Body limit `LocalCreateRequest.maxBodyBytes`.
    public static let terminals = "/v1/local/terminals"
    /// POST `LocalRestoreCompleteRequest`, answered with `LocalRestoreCompleteResponse`.
    public static let restoreComplete = "/v1/local/restore-complete"
    /// GET: the calling client's `TerminalUsage` (per `Belfry-Client` name).
    public static let usage = "/v1/local/usage"
    /// GET: the host's `BelfryStatusReport` (issue 0029); 404 on a server that doesn't keep one.
    public static let serverStatus = "/v1/local/status"
    /// The document store (issue 0182, `DocumentsService`). `GET documents/{collection}` answers
    /// `DocumentList`; `GET`, `PUT` (`LocalDocumentPut`) and `DELETE` (query `ifRevision` and
    /// `writeId`) on `documents/{collection}/{id}` answer `Document` and `DocumentWriteResult`.
    /// Refusals are `DocumentRefusal`s. Any local client; the writer is its `Belfry-Client` name.
    public static let documents = "/v1/local/documents"

    public static func documents(_ collection: String) -> String { "\(documents)/\(collection)" }
    public static func document(_ collection: String, _ id: String) -> String { "\(documents)/\(collection)/\(id)" }

    public static func terminal(_ id: String) -> String { "\(terminals)/\(id)" }
    /// POST `LocalSignalRequest`; the control secret on a `creatorOnly` process.
    public static func signal(_ id: String) -> String { "\(terminal(id))/signal" }
    /// POST, no body: ends the controller's stream with 4003 (`BelfryCloseCode.detached`) and
    /// leaves the terminal running (issue 0143); 409 when nobody controls it. The control secret
    /// on a `creatorOnly` process.
    public static func release(_ id: String) -> String { "\(terminal(id))/release" }
    /// PUT `TerminalAttention`; the status or control secret.
    public static func attention(_ id: String) -> String { "\(terminal(id))/attention" }
    /// POST `OpenLinkRequest`, answered with `OpenLinkResponse`; the status or control secret
    /// (issue 0168). 429 `rate_limited` past the rate or while a request is pending.
    public static func open(_ id: String) -> String { "\(terminal(id))/open" }
    /// POST `ClientKindRequest` (issue 0187): the status or control secret, from a process that is
    /// part of the terminal (409 `not_in_terminal` otherwise). A refusal (400, 404, 409, 429 with
    /// `ErrorBody.reason` `pending` or `rate` and `Retry-After`) is answered at once; otherwise
    /// the 200 head comes at once and `ClientKindResponse` follows when the request ends, the
    /// body ending when the connection closes (no `Content-Length`). Closing the connection
    /// first withdraws the request (`callerGone`).
    public static func request(_ id: String) -> String { "\(terminal(id))/request" }
    /// GET `ClientControllerInfo` (issue 0187); the status or control secret.
    public static func controller(_ id: String) -> String { "\(terminal(id))/controller" }
    /// PUT `LocalStatusRequest`; the status or control secret.
    public static func status(_ id: String) -> String { "\(terminal(id))/status" }
    /// PATCH `LocalLabelsRequest`, answered with `LocalLabelsResponse`; the control secret.
    public static func labels(_ id: String) -> String { "\(terminal(id))/labels" }
    /// PATCH `TerminalTagsRequest`, answered with `TerminalTagsResponse` (issue 0109). Any local
    /// client may tag; a `creatorOnly` process needs its creator with the control secret, as for
    /// signals.
    public static func tags(_ id: String) -> String { "\(terminal(id))/tags" }
    /// PATCH `TerminalDescriptionRequest`, answered with `TerminalDescriptionResponse` (issue
    /// 0110). The same rules as tags; running processes only.
    public static func description(_ id: String) -> String { "\(terminal(id))/description" }
    /// PUT `LocalMetadataRequest`: the creator's opaque blob (at most
    /// `LocalMetadataRequest.maxBytes`); GET answers with the same body. Creator only.
    public static func metadata(_ id: String) -> String { "\(terminal(id))/metadata" }
}

/// A local spawn: argv and cwd are used verbatim; env is layered over the host's base shell
/// environment (issue 0207), then the `BelfryEnvironment` names. Never logged and never
/// returned; its descriptions are redacted.
public struct LocalCreateRequest: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// argv can be long (a Seatbelt profile inline), so the local body limit is macOS `ARG_MAX`.
    public static let maxBodyBytes = 1024 * 1024

    /// `argv[0]` is the program, found on the resulting `PATH` when it has no slash.
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: String?
    /// What `TerminalInfo.command` shows (`claude`, say), never the argv.
    public var displayName: String?
    /// A client-chosen id; the server picks one when nil.
    public var id: String?
    public var clientMetadata: String?
    public var columns: Int
    public var rows: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var labels: [String: String]
    public var kind: TerminalKind
    public var controllerPolicy: ControllerPolicy
    public var exportSecrets: [SecretScope]
    /// Nil is `agent` on the local tier.
    public var purpose: TerminalPurpose?
    /// See `TerminalTags`; missing from older clients. The terminal's `client` is the caller's
    /// `Belfry-Client` name.
    public var tags: [String]
    /// `description` on the wire (`TerminalDescription`; issue 0110): this type's own
    /// `description` is its redacted log text.
    public var terminalDescription: String?
    /// Create the terminal as the device that created the caller's own terminal (issue 0208,
    /// `ServerCapability.localCreateAsParent`): the request carries that terminal's status or
    /// control secret in `BelfryHeaders.secret`, and the caller must be part of it. Nil (omitted)
    /// for an ordinary create; a server without the capability ignores it.
    public var asParent: Bool?
    /// The parent terminal's id, which the server fills in after checking an `asParent` create
    /// so the provider records `TerminalInfo.parent`. Never on the wire.
    public var parent: String?
    /// Makes the create safe to repeat (issue 0226, `CreateRequestID`). Needs
    /// `ServerCapability.terminalsCreateOnce`; an older server ignores it.
    public var requestID: String?

    public init(arguments: [String], environment: [String: String] = [:], workingDirectory: String? = nil,
                displayName: String? = nil, id: String? = nil, clientMetadata: String? = nil, columns: Int = 80,
                rows: Int = 24, pixelWidth: Int = 0, pixelHeight: Int = 0, labels: [String: String] = [:],
                kind: TerminalKind = .terminal, controllerPolicy: ControllerPolicy = .any,
                exportSecrets: [SecretScope] = [.status], purpose: TerminalPurpose? = nil, tags: [String] = [],
                terminalDescription: String? = nil, asParent: Bool? = nil, requestID: String? = nil) {
        self.requestID = requestID
        self.tags = tags
        self.terminalDescription = terminalDescription
        self.asParent = asParent
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.displayName = displayName
        self.id = id
        self.clientMetadata = clientMetadata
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

    /// Why this is invalid, or nil.
    public var problem: String? {
        if arguments.isEmpty || arguments[0].isEmpty { return "arguments must name a program" }
        if columns < 1 || rows < 1 || columns > 4096 || rows > 4096 { return "grid out of range" }
        return TerminalLabels.problem(with: labels) ?? TerminalTags.problem(with: tags)
            ?? terminalDescription.flatMap(TerminalDescription.problem(with:)) ?? CreateRequestID.problem(with: requestID)
    }

    private enum CodingKeys: String, CodingKey {
        case arguments, environment, workingDirectory, displayName, id, clientMetadata, columns, rows, pixelWidth, pixelHeight
        case labels, kind, controllerPolicy, exportSecrets, purpose, tags, asParent, requestID
        case terminalDescription = "description"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(arguments: try c.decode([String].self, forKey: .arguments),
                  environment: try c.decode([String: String].self, forKey: .environment),
                  workingDirectory: try c.decodeIfPresent(String.self, forKey: .workingDirectory),
                  displayName: try c.decodeIfPresent(String.self, forKey: .displayName),
                  id: try c.decodeIfPresent(String.self, forKey: .id),
                  clientMetadata: try c.decodeIfPresent(String.self, forKey: .clientMetadata),
                  columns: try c.decode(Int.self, forKey: .columns), rows: try c.decode(Int.self, forKey: .rows),
                  pixelWidth: try c.decode(Int.self, forKey: .pixelWidth), pixelHeight: try c.decode(Int.self, forKey: .pixelHeight),
                  labels: try c.decode([String: String].self, forKey: .labels),
                  kind: try c.decodeKnown(TerminalKind.self, forKey: .kind),
                  controllerPolicy: try c.decodeKnown(ControllerPolicy.self, forKey: .controllerPolicy),
                  exportSecrets: try c.decodeKnown([SecretScope].self, forKey: .exportSecrets),
                  purpose: try c.decodeIfPresent(TerminalPurpose.self, forKey: .purpose),
                  tags: try c.decodeIfPresent([String].self, forKey: .tags) ?? [],
                  terminalDescription: try c.decodeIfPresent(String.self, forKey: .terminalDescription),
                  asParent: try c.decodeIfPresent(Bool.self, forKey: .asParent),
                  requestID: try c.decodeIfPresent(String.self, forKey: .requestID))
    }

    public var description: String {
        "LocalCreateRequest(\(arguments.count) arguments, \(environment.count) env, display: \(displayName ?? "-"))"
    }

    public var debugDescription: String { description }
}

public struct LocalSignalRequest: Codable, Sendable, Equatable {
    /// The signal number on the server's platform (the local tier is always the same machine).
    public var signal: Int32

    public init(signal: Int32) {
        self.signal = signal
    }
}

/// Nil clears the status.
public struct LocalStatusRequest: Codable, Sendable, Equatable {
    public var status: TerminalStatus?

    public init(status: TerminalStatus?) {
        self.status = status
    }
}

/// Sets, then removes; the result must still follow `TerminalLabels`.
public struct LocalLabelsRequest: Codable, Sendable, Equatable {
    public var set: [String: String]
    public var remove: [String]

    public init(set: [String: String] = [:], remove: [String] = []) {
        self.set = set
        self.remove = remove
    }
}

public struct LocalLabelsResponse: Codable, Sendable, Equatable {
    public var labels: [String: String]

    public init(labels: [String: String]) {
        self.labels = labels
    }
}

public struct LocalMetadataRequest: Codable, Sendable, Equatable {
    public static let maxBytes = 64 * 1024

    public var metadata: String?

    public init(metadata: String?) {
        self.metadata = metadata
    }
}

/// After a restart, the caller names the processes it reclaimed; the server reaps only the
/// unclaimed ones whose creator is the caller's own local client.
public struct LocalRestoreCompleteRequest: Codable, Sendable, Equatable {
    public var claimed: [String]

    public init(claimed: [String]) {
        self.claimed = claimed
    }
}

/// The processes `restore-complete` ended.
public struct LocalRestoreCompleteResponse: Codable, Sendable, Equatable {
    public var reaped: [String]

    public init(reaped: [String]) {
        self.reaped = reaped
    }
}
