// ClientKindRequest.swift

import Foundation

/// Client requests of a kind the client defines (issue 0187): a process in a terminal sends an
/// opaque body to the client in control of that terminal (`batty/1` for Batty) and gets its
/// opaque answer. Belfry never reads, parses or logs either body; it checks who asks, limits how
/// often, and carries both on the `clientRequest` and `clientReply` frames.
///
/// The exchange: the server sends `ClientRequest {id, token, body, requester, wait}`; the client
/// answers `received` within `ClientRequestLimits.answerTimeout`; the server confirms with
/// `ClientRequest {id, proceed: true}`; only then does the client act, and it answers `done`
/// (with its own `body`) within `wait`. A request that stops early is withdrawn with
/// `ClientRequest {id, cancelled: true, reason}`.
public enum ClientKindRequests {
    /// The most UTF-8 bytes of a request or answer body.
    public static let maxBodyBytes = 16 * 1024
    /// The longest `wait`, in seconds, counted from `received`.
    public static let maxWaitSeconds = 120
    /// `wait` when the request leaves it out.
    public static let defaultWaitSeconds = 60
    /// The deepest nesting accepted in the route's JSON envelope.
    public static let maxRequestDepth = 8
    /// The deepest nesting accepted in a `clientRequest` or `clientReply` frame.
    public static let maxFrameDepth = 32

    /// Why `kind` can't be sent through `BelfryLocalPaths.request`, or nil. Belfry's own tokens
    /// (`open/1`) keep their own routes and rules.
    public static func kindProblem(_ kind: String) -> String? {
        guard ClientAdvertisement.isValidToken(kind) else {
            return "kind must be a token such as batty/1: 1 to 32 bytes of [a-z0-9._+-], one /, a numeric major"
        }
        if ClientRequestToken.all.contains(kind) { return "\(kind) has its own route" }
        return nil
    }
}

/// Who asked, as the server proved it: the caller's pid and executable name (a claim about which
/// program it is, nothing more), and which of the terminal's secrets it used.
public struct ClientRequester: Codable, Sendable, Hashable {
    public var pid: Int32
    public var name: String
    public var secret: SecretScope

    public init(pid: Int32, name: String, secret: SecretScope) {
        self.pid = pid
        self.name = name
        self.secret = secret
    }
}

/// Why the server withdrew a request from the client (`ClientRequest.reason`).
public enum ClientRequestCancelReason: BelfryOpenEnum {
    /// The caller's connection closed (Ctrl-C, a cancelled MCP call).
    case callerGone
    /// No `received` within `ClientRequestLimits.answerTimeout`, or no `done` within `wait`.
    case timedOut
    /// Another client took control of the terminal, or this stream was demoted.
    case controlMoved
    case unknown(String)

    public static let allCases: [ClientRequestCancelReason] = [.callerGone, .timedOut, .controlMoved]

    public var rawValue: String {
        switch self {
        case .callerGone: "callerGone"
        case .timedOut: "timedOut"
        case .controlMoved: "controlMoved"
        case .unknown(let value): value
        }
    }
}

/// Why a received request ended `pending` (`ClientKindResponse.reason`). Either way it isn't
/// known whether the client acted.
public enum ClientRequestPendingReason: BelfryOpenEnum {
    /// No `done` within `wait`.
    case timedOut
    /// The controller's stream ended after `received`.
    case detached
    case unknown(String)

    public static let allCases: [ClientRequestPendingReason] = [.timedOut, .detached]

    public var rawValue: String {
        switch self {
        case .timedOut: "timedOut"
        case .detached: "detached"
        case .unknown(let value): value
        }
    }
}

/// `POST /v1/local/terminals/{id}/request` (`BelfryLocalPaths.request`).
public struct ClientKindRequest: Codable, Sendable, Equatable {
    /// The client's token (`batty/1`).
    public var kind: String
    /// The request, as a JSON string holding the original UTF-8; never parsed by Belfry.
    public var body: String
    /// Seconds the client has after `received`, 1 to `ClientKindRequests.maxWaitSeconds`.
    public var wait: Int?

    public init(kind: String, body: String, wait: Int? = nil) {
        self.kind = kind
        self.body = body
        self.wait = wait
    }

    /// What is wrong with the request, or nil. Never quotes the body.
    public var problem: String? {
        if let problem = ClientKindRequests.kindProblem(kind) { return problem }
        if body.utf8.count > ClientKindRequests.maxBodyBytes {
            return "the body is longer than \(ClientKindRequests.maxBodyBytes) bytes"
        }
        if let wait, !(1...ClientKindRequests.maxWaitSeconds).contains(wait) {
            return "wait must be 1 to \(ClientKindRequests.maxWaitSeconds) seconds"
        }
        return nil
    }

    public var waitSeconds: Int { wait ?? ClientKindRequests.defaultWaitSeconds }
}

/// The outcome of a `ClientKindRequest`, always 200 once the request was valid and allowed.
public struct ClientKindResponse: Codable, Sendable, Equatable {
    /// `done`, `declined`, `noAnswer`, `pending`, `unsupported` or `noClient`.
    public var answer: ClientRequestAnswer
    public var kind: String
    /// Whether the client said `received`. False means nothing was done and nothing will be, so
    /// a retry is safe.
    public var received: Bool
    /// With `done`: the client's answer, the original UTF-8 as a JSON string.
    public var body: String?
    /// With `pending`: `timedOut` or `detached`.
    public var reason: ClientRequestPendingReason?
    /// With `unsupported`: the controller's self-reported app (`Batty/1.7.0`), else its device or
    /// local client name.
    public var app: String?

    public init(answer: ClientRequestAnswer, kind: String, received: Bool = false, body: String? = nil,
                reason: ClientRequestPendingReason? = nil, app: String? = nil) {
        self.answer = answer
        self.kind = kind
        self.received = received
        self.body = body
        self.reason = reason
        self.app = app
    }
}

/// `GET /v1/local/terminals/{id}/controller` (`BelfryLocalPaths.controller`): what the client in
/// control accepts, without its device details.
public struct ClientControllerInfo: Codable, Sendable, Equatable {
    public var controlled: Bool
    /// The tokens its attach listed (`accept=`).
    public var accepts: [String]
    /// Its self-reported `app`, when it sent one.
    public var app: String?

    public init(controlled: Bool, accepts: [String] = [], app: String? = nil) {
        self.controlled = controlled
        self.accepts = accepts
        self.app = app
    }
}

/// A scan of JSON bytes for nesting depth, run before decoding untrusted input so a deeply
/// nested document is refused instead of recursing the decoder off its stack.
public enum JSONNesting {
    /// The depth untrusted JSON may nest to when nothing tighter applies: deeper than anything
    /// Belfry writes, and far short of the roughly 300 levels at which decoding a `JSONValue`
    /// overflows a 512 KB concurrency thread's stack (issue 0188).
    public static let maxDepth = 64

    /// Thrown by `decodeUntrusted` for bytes nested deeper than its limit.
    public struct TooDeep: Error, Equatable {
        public let limit: Int

        public init(limit: Int) { self.limit = limit }
    }

    /// Whether `bytes` nest arrays and objects deeper than `depth`. Strings are skipped,
    /// escapes included; malformed input is left for the decoder to refuse.
    public static func exceeds(_ bytes: some Sequence<UInt8>, depth: Int) -> Bool {
        var level = 0
        var inString = false
        var escaped = false
        for byte in bytes {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                level += 1
                if level > depth { return true }
            case UInt8(ascii: "]"), UInt8(ascii: "}"): level = max(level - 1, 0)
            default: break
            }
        }
        return false
    }
}

extension JSONDecoder {
    /// `type` from bytes a device, the local tier or a file supplied: refused with
    /// `JSONNesting.TooDeep` before parsing when they nest deeper than `maxDepth`.
    public func decodeUntrusted<T: Decodable>(_ type: T.Type, from data: Data, maxDepth: Int = JSONNesting.maxDepth) throws -> T {
        guard !JSONNesting.exceeds(data, depth: maxDepth) else { throw JSONNesting.TooDeep(limit: maxDepth) }
        return try decode(type, from: data)
    }
}
