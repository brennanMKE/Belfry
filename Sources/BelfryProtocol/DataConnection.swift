// DataConnection.swift

import Foundation

/// The data connection's own protocol version, sent in `DataHello.protocol`.
public enum DataConnectionProtocol {
    public static let current = 1
    /// The WebSocket path on the pinned mutual-TLS listener.
    public static let path = "/v1/connect"
}

/// What one device may do on data connections. Starting values are `standard`.
public struct DataLimits: Codable, Sendable, Equatable {
    /// `/v1/connect` connections per device (room for a reconnect overlapping the old one). One
    /// more closes the device's oldest with 1013 (`BelfryCloseReason.replacedByNewerConnection`).
    public var connectionsPerDevice: Int
    /// Open subscriptions per connection.
    public var subscriptionsPerConnection: Int
    /// Opens and requests per device, across its connections: a token bucket of
    /// `operationsBurst`, refilled at this rate. Only `open` and `request` frames count. `pause`,
    /// `resume` and `close` never spend from it and are never refused for rate: they lower the
    /// server's load, and a client sends bursts of them (window occlusion, tab switches).
    public var operationsPerMinute: Int
    /// The bucket's size: how many opens and requests may arrive at once (see `operationsPerMinute`).
    public var operationsBurst: Int
    /// The largest message either side sends, envelope included.
    public var maxMessageBytes: Int
    /// The shortest time between two snapshots on one subscription.
    public var minimumSnapshotIntervalSeconds: Double

    public init(connectionsPerDevice: Int, subscriptionsPerConnection: Int, operationsPerMinute: Int,
                operationsBurst: Int, maxMessageBytes: Int, minimumSnapshotIntervalSeconds: Double) {
        self.connectionsPerDevice = connectionsPerDevice
        self.subscriptionsPerConnection = subscriptionsPerConnection
        self.operationsPerMinute = operationsPerMinute
        self.operationsBurst = operationsBurst
        self.maxMessageBytes = maxMessageBytes
        self.minimumSnapshotIntervalSeconds = minimumSnapshotIntervalSeconds
    }

    public static let standard = DataLimits(connectionsPerDevice: 2, subscriptionsPerConnection: 32,
                                            operationsPerMinute: 60, operationsBurst: 20,
                                            maxMessageBytes: 2 * 1024 * 1024, minimumSnapshotIntervalSeconds: 1)
}

/// Server → client, first on channel 0.
public struct DataHello: Codable, Sendable, Equatable {
    public var `protocol`: Int
    /// A random id made when the server process starts. A client drops frames and `seq` values
    /// from an earlier epoch (before a restart or hand-off).
    public var epoch: String
    /// `ServerInfo.capabilities` filtered by this device's permissions.
    public var capabilities: [String]
    public var limits: DataLimits

    public init(protocol: Int = DataConnectionProtocol.current, epoch: String, capabilities: [String], limits: DataLimits) {
        self.protocol = `protocol`
        self.epoch = epoch
        self.capabilities = capabilities
        self.limits = limits
    }

    /// A new random epoch.
    public static func makeEpoch() -> String { UUID().uuidString.lowercased() }
}

/// Client → server: subscribe to `service/version` on the frame's channel.
public struct DataOpen: Codable, Sendable, Equatable {
    /// A `DataServiceName`.
    public var service: String
    /// The major version, as in the capability.
    public var version: Int
    /// What to subscribe to within the service (`list`, `process`, `status`, `stream`).
    public var topic: String
    /// The topic's parameters; their shape is the service's.
    public var params: JSONValue?

    public init(service: String, version: Int, topic: String, params: JSONValue? = nil) {
        self.service = service
        self.version = version
        self.topic = topic
        self.params = params
    }
}

/// Server → client: the subscription is live; snapshots or events follow.
public struct DataOpened: Codable, Sendable, Equatable {
    public var service: String
    public var version: Int
    /// The dialect the server answers in, for a service that has one.
    public var dialect: String?
    /// The optional field groups this server fills for the subscription (for example `thermal`,
    /// `memory.wired`), so a client can lay out a view before the first snapshot.
    public var groups: [String]?

    public init(service: String, version: Int, dialect: String? = nil, groups: [String]? = nil) {
        self.service = service
        self.version = version
        self.dialect = dialect
        self.groups = groups
    }
}

/// Why an open or request was refused. Decodes any string, so a client keeps working when a newer
/// server sends a code it doesn't know.
public enum DataErrorCode: Sendable, Hashable, Codable, RawRepresentable, CustomStringConvertible {
    /// The server doesn't offer this service.
    case unknownService
    /// The server offers the service, but not at this major version.
    case unsupportedVersion
    /// The query is in a dialect this server doesn't speak (`logs/1+journald` on a Mac).
    case unsupportedDialect
    /// The service has no such topic or request name.
    case unknownRequest
    /// This device isn't allowed.
    case notPermitted
    /// The target doesn't exist, or this device may not see it.
    case notFound
    /// The params are missing, malformed or out of range.
    case badParams
    /// A per-device or per-server limit was reached.
    case limit
    /// The channel is 0 or already open.
    case badChannel
    /// The service failed to produce an answer.
    case failed
    /// The service didn't answer within its deadline (`files/1`: macOS may be asking for
    /// permission on the server's screen).
    case timedOut
    case other(String)

    public init(rawValue: String) {
        self = Self.known.first { $0.rawValue == rawValue } ?? .other(rawValue)
    }

    private static let known: [DataErrorCode] = [
        .unknownService, .unsupportedVersion, .unsupportedDialect, .unknownRequest, .notPermitted,
        .notFound, .badParams, .limit, .badChannel, .failed, .timedOut,
    ]

    public var rawValue: String {
        switch self {
        case .unknownService: "unknownService"
        case .unsupportedVersion: "unsupportedVersion"
        case .unsupportedDialect: "unsupportedDialect"
        case .unknownRequest: "unknownRequest"
        case .notPermitted: "notPermitted"
        case .notFound: "notFound"
        case .badParams: "badParams"
        case .limit: "limit"
        case .badChannel: "badChannel"
        case .failed: "failed"
        case .timedOut: "timedOut"
        case .other(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    /// The path is in a location macOS guards with a privacy prompt, and the server didn't touch
    /// it because the request didn't ask it to (`files/1` `list`, `git/1` `diff`). An `other`
    /// value rather than a case, so clients that switch over every case still build.
    public static let needsPermissionOnServer = DataErrorCode.other("needsPermissionOnServer")
    /// A conditional write found the target changed (`documents/1`, issue 0182); `DataError.revision`
    /// says what it is now. An `other` value, as `needsPermissionOnServer`.
    public static let conflict = DataErrorCode.other("conflict")
}

/// A refusal or a failed request. `message` is for people; it never echoes params. `reason` is
/// for code: it tells apart refusals that share a `code` (see `DataErrorReason`). Absent from
/// older servers, and a value this client doesn't know is kept as is.
public struct DataError: Codable, Sendable, Equatable, Error {
    public var code: DataErrorCode
    public var message: String?
    public var reason: String?
    /// `conflict`: the target's current revision; absent when it doesn't exist.
    public var revision: UInt64?

    public init(code: DataErrorCode, message: String? = nil, reason: String? = nil, revision: UInt64? = nil) {
        self.code = code
        self.message = message
        self.reason = reason
        self.revision = revision
    }
}

/// The `DataError.reason` values this server sends. Plain strings rather than an enum, so new
/// reasons reach older clients unchanged.
public enum DataErrorReason {
    /// `limit`: the device has as many subscriptions to the service as it may (logs/1: 2).
    public static let perDevice = "perDevice"
    /// `limit`: the server runs as many distinct sources of the service as it may (logs/1: 4
    /// distinct queries).
    public static let perHost = "perHost"
    /// `limit`: the server is already running as many log history requests as it may.
    public static let showBusy = "showBusy"
    /// `limit`: the log history since then is more than the server returns (32 MiB of `log show`
    /// output).
    public static let showTooLarge = "showTooLarge"
    /// `limit`: the device used up its budget of opens and requests; the message says when to
    /// try again.
    public static let operationBudget = "operationBudget"
    /// `limit`: the connection has as many subscriptions as it may.
    public static let perConnectionSubscriptions = "perConnectionSubscriptions"
    /// `limit`: the connection has as many requests in flight as it may.
    public static let perConnectionRequests = "perConnectionRequests"
    /// `limit`: the server is still waiting on as many file reads as it runs at once.
    public static let readsBusy = "readsBusy"
    /// `limit` (`documents/1`): the document's body and summary are over `DocumentLimits.documentBytes`.
    public static let documentSize = "documentSize"
    /// `limit`: the collection holds `DocumentLimits.documentsPerCollection` documents.
    public static let documentCount = "documentCount"
    /// `limit`: the write would take the collection over `DocumentLimits.collectionBytes`.
    public static let collectionSize = "collectionSize"
    /// `limit`: the server holds `DocumentLimits.collections` collections.
    public static let collectionCount = "collectionCount"
    /// `conflict`: `ifAbsent`, and the document exists.
    public static let exists = "exists"
    /// `conflict`: `ifRevision`, and the document is at another revision.
    public static let changed = "changed"
    /// `conflict`: `ifRevision`, and the document doesn't exist.
    public static let absent = "absent"
    /// `conflict` (`documents/1`): `ifAbsent`, and a document whose id differs only in letter case
    /// exists (issue 0232). Ids are found in any case, so write to that one.
    public static let duplicateId = "duplicateId"
}

/// Why the server ended a subscription. Decodes any string.
public enum DataEndReason: Sendable, Hashable, Codable, RawRepresentable, CustomStringConvertible {
    /// What the subscription watched is gone (the terminal or process ended).
    case targetEnded
    /// The device lost the permission the subscription needed.
    case permissionRemoved
    /// The client didn't keep up.
    case tooSlow
    /// The producer failed (for example, `log` exited).
    case failed
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "targetEnded": self = .targetEnded
        case "permissionRemoved": self = .permissionRemoved
        case "tooSlow": self = .tooSlow
        case "failed": self = .failed
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .targetEnded: "targetEnded"
        case .permissionRemoved: "permissionRemoved"
        case .tooSlow: "tooSlow"
        case .failed: "failed"
        case .other(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Server → client: the subscription is over; the channel may be opened again.
public struct DataEnded: Codable, Sendable, Equatable {
    public var reason: DataEndReason
    public var message: String?

    public init(reason: DataEndReason, message: String? = nil) {
        self.reason = reason
        self.message = message
    }
}

/// Client → server: a one-off request scoped to the subscription on the frame's channel
/// (`diff` on a `git/1 status`, `openFiles` on a `processes/1 process`).
public struct DataRequest: Codable, Sendable, Equatable {
    public var name: String
    public var params: JSONValue?

    public init(name: String, params: JSONValue? = nil) {
        self.name = name
        self.params = params
    }
}

/// Server → client: the answer to a request, `{"ok": value}` or `{"error": {code, message}}`.
public enum DataResponse: Codable, Sendable, Equatable {
    case ok(JSONValue)
    case error(DataError)

    private enum CodingKeys: String, CodingKey { case ok, error }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let error = try container.decodeIfPresent(DataError.self, forKey: .error) {
            self = .error(error)
        } else {
            self = .ok(try container.decodeIfPresent(JSONValue.self, forKey: .ok) ?? .null)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ok(let value): try container.encode(value, forKey: .ok)
        case .error(let error): try container.encode(error, forKey: .error)
        }
    }
}

/// The JSON of an `events` frame: a batch of records (log records for `logs/1`) and how many
/// records the server dropped since the previous batch because the client or the rate cap fell
/// behind. The oldest are dropped first.
public struct DataEventBatch<Record: Codable & Sendable>: Codable, Sendable {
    public var dropped: UInt64
    public var records: [Record]

    public init(dropped: UInt64 = 0, records: [Record]) {
        self.dropped = dropped
        self.records = records
    }

    private enum CodingKeys: String, CodingKey { case dropped, records }

    /// A missing `dropped` is 0 and missing `records` is empty.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dropped = try container.decodeIfPresent(UInt64.self, forKey: .dropped) ?? 0
        records = try container.decodeIfPresent([Record].self, forKey: .records) ?? []
    }
}

extension DataEventBatch: Equatable where Record: Equatable {}

/// One binary WebSocket message on a data connection (`/v1/connect`):
///
/// ```
/// u8  type
/// u32 channel   0 = the connection; a subscription's channel is chosen by the client, nonzero
/// ... payload   by type; JSON through BelfryJSON (ISO 8601 dates)
/// ```
///
/// Integers are big-endian; WebSocket delimits messages, so there is no length prefix. Types are
/// only ever added; a receiver skips a type it doesn't know (`DecodeError.unknownType`). `seq`
/// counts up from 1 on each channel and restarts when the channel is opened again; together with
/// `DataHello.epoch` it lets a client drop stale frames.
///
/// State subscriptions are newest-wins: the server holds at most one unsent snapshot per channel.
/// A paused channel gets nothing; resume sends one fresh snapshot.
public enum DataFrame: Sendable, Equatable {
    /// Server → client, first, on channel 0.
    case hello(DataHello)
    /// Client → server: subscribe on `channel`.
    case open(channel: UInt32, DataOpen)
    /// Server → client.
    case opened(channel: UInt32, DataOpened)
    /// Server → client: the open was refused; the channel is free again.
    case refused(channel: UInt32, DataError)
    /// Client → server: stop sending on `channel` until `resume`.
    case pause(channel: UInt32)
    /// Client → server.
    case resume(channel: UInt32)
    /// Client → server: end the subscription.
    case close(channel: UInt32)
    /// Server → client: the server ended the subscription.
    case ended(channel: UInt32, DataEnded)
    /// Client → server: `requestID` is the client's, echoed in the response.
    case request(channel: UInt32, requestID: UInt32, DataRequest)
    /// Server → client.
    case response(channel: UInt32, requestID: UInt32, DataResponse)
    /// Server → client: the subscription's whole state, as the service's JSON.
    case snapshot(channel: UInt32, seq: UInt64, json: Data)
    /// Server → client: a `DataEventBatch` as JSON.
    case events(channel: UInt32, seq: UInt64, json: Data)

    enum Kind: UInt8 {
        case hello = 1, open, opened, refused, pause, resume, close, ended, request, response
        case snapshot = 16
        case events = 18
    }

    /// Type numbers that are reserved and never sent in protocol 1: 17 (`delta`) and 32 and up
    /// (protocol v2: credits, terminal channels).
    public static func isReserved(_ type: UInt8) -> Bool { type == 17 || type >= 32 }

    public enum DecodeError: Error, Equatable {
        case empty
        /// Shorter than the type and channel.
        case truncated
        case unknownType(UInt8)
        case malformed(UInt8)
        /// An open (`requestID` nil) or request whose params nest deeper than
        /// `DataFrame.maxParamsDepth`; refused with `badParams` while the connection stays up.
        case paramsTooDeep(channel: UInt32, requestID: UInt32?)
    }

    /// How deep the params of an open or request may nest.
    public static let maxParamsDepth = 32

    public var channel: UInt32 {
        switch self {
        case .hello: 0
        case .open(let channel, _), .opened(let channel, _), .refused(let channel, _), .pause(let channel),
             .resume(let channel), .close(let channel), .ended(let channel, _), .request(let channel, _, _),
             .response(let channel, _, _), .snapshot(let channel, _, _), .events(let channel, _, _):
            channel
        }
    }

    /// A snapshot of `state`, encoded with `BelfryJSON`.
    public static func snapshot<T: Encodable>(channel: UInt32, seq: UInt64, state: T) throws -> DataFrame {
        .snapshot(channel: channel, seq: seq, json: try BelfryJSON.encoder().encode(state))
    }

    /// An events frame of `batch`, encoded with `BelfryJSON`.
    public static func events<R>(channel: UInt32, seq: UInt64, batch: DataEventBatch<R>) throws -> DataFrame {
        .events(channel: channel, seq: seq, json: try BelfryJSON.encoder().encode(batch))
    }

    /// The JSON of a snapshot or events frame decoded as `type`; nil for other frames.
    public func decodePayload<T: Decodable>(_ type: T.Type) throws -> T? {
        switch self {
        case .snapshot(_, _, let json), .events(_, _, let json): try BelfryJSON.decoder().decodeUntrusted(type, from: json)
        default: nil
        }
    }

    public func encoded() throws -> Data {
        var data = Data()
        func header(_ kind: Kind) {
            data.append(kind.rawValue)
            data.appendDataBigEndian(channel)
        }
        func json<T: Encodable>(_ value: T) throws { data.append(try BelfryJSON.encoder().encode(value)) }
        switch self {
        case .hello(let hello):
            header(.hello); try json(hello)
        case .open(_, let open):
            header(.open); try json(open)
        case .opened(_, let opened):
            header(.opened); try json(opened)
        case .refused(_, let error):
            header(.refused); try json(error)
        case .pause:
            header(.pause)
        case .resume:
            header(.resume)
        case .close:
            header(.close)
        case .ended(_, let ended):
            header(.ended); try json(ended)
        case .request(_, let id, let request):
            header(.request); data.appendDataBigEndian(id); try json(request)
        case .response(_, let id, let response):
            header(.response); data.appendDataBigEndian(id); try json(response)
        case .snapshot(_, let seq, let body):
            header(.snapshot); data.appendDataBigEndian(seq); data.append(body)
        case .events(_, let seq, let body):
            header(.events); data.appendDataBigEndian(seq); data.append(body)
        }
        return data
    }

    public init(decoding data: Data) throws(DecodeError) {
        guard let type = data.first else { throw .empty }
        guard let kind = Kind(rawValue: type) else { throw .unknownType(type) }
        guard data.count >= 5 else { throw .truncated }
        let channel: UInt32 = data.dataBigEndian(at: 1)
        let payload = Data(data.dropFirst(5))

        func decode<T: Decodable>(_: T.Type, _ bytes: Data = payload) throws(DecodeError) -> T {
            do { return try BelfryJSON.decoder().decodeUntrusted(T.self, from: bytes) } catch { throw .malformed(type) }
        }
        func checkParams(_ bytes: Data, requestID: UInt32? = nil) throws(DecodeError) {
            if JSONNesting.exceeds(bytes, depth: Self.maxParamsDepth + 1) {
                throw .paramsTooDeep(channel: channel, requestID: requestID)
            }
        }
        func empty() throws(DecodeError) { guard payload.isEmpty else { throw .malformed(type) } }

        switch kind {
        case .hello:
            guard channel == 0 else { throw .malformed(type) }
            self = .hello(try decode(DataHello.self))
        case .open:
            try checkParams(payload)
            self = .open(channel: channel, try decode(DataOpen.self))
        case .opened: self = .opened(channel: channel, try decode(DataOpened.self))
        case .refused: self = .refused(channel: channel, try decode(DataError.self))
        case .pause: try empty(); self = .pause(channel: channel)
        case .resume: try empty(); self = .resume(channel: channel)
        case .close: try empty(); self = .close(channel: channel)
        case .ended: self = .ended(channel: channel, try decode(DataEnded.self))
        case .request, .response:
            guard payload.count >= 4 else { throw .malformed(type) }
            let id: UInt32 = payload.dataBigEndian(at: 0)
            let body = Data(payload.dropFirst(4))
            if kind == .request { try checkParams(body, requestID: id) }
            self = kind == .request
                ? .request(channel: channel, requestID: id, try decode(DataRequest.self, body))
                : .response(channel: channel, requestID: id, try decode(DataResponse.self, body))
        case .snapshot, .events:
            guard payload.count >= 8 else { throw .malformed(type) }
            let seq: UInt64 = payload.dataBigEndian(at: 0)
            let body = Data(payload.dropFirst(8))
            self = kind == .snapshot ? .snapshot(channel: channel, seq: seq, json: body)
                                     : .events(channel: channel, seq: seq, json: body)
        }
    }
}

extension Data {
    fileprivate mutating func appendDataBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate func dataBigEndian<T: FixedWidthInteger>(at offset: Int) -> T {
        let start = startIndex + offset
        return (0..<MemoryLayout<T>.size).reduce(T(0)) { $0 << 8 | T(self[start + $1]) }
    }
}
