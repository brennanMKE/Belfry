// ClientRequestState.swift

import Foundation

/// What became of a terminal's client requests (issue 0214), read with `BelfryPaths.requests`:
/// the client in control as requests see it, and the last `ClientRequestHistory.maxRecords`
/// requests, oldest first. Kept in memory only and never with a request's or answer's body, an
/// `open/1` URL or the requester.
public struct ClientRequestState: Codable, Sendable, Equatable {
    public var terminal: String
    /// `controlled: false` when nobody controls the terminal; otherwise the tokens its attach
    /// listed and its self-reported `app`.
    public var controller: ClientControllerInfo
    public var requests: [ClientRequestRecord]

    public init(terminal: String, controller: ClientControllerInfo, requests: [ClientRequestRecord] = []) {
        self.terminal = terminal
        self.controller = controller
        self.requests = requests
    }
}

public enum ClientRequestHistory {
    /// The requests kept per terminal.
    public static let maxRecords = 8
    /// The terminals kept; past it, the one changed longest ago is dropped.
    public static let maxTerminals = 256
}

/// Where a request got to (`ClientRequestRecord.stage`).
public enum ClientRequestStage: BelfryOpenEnum {
    /// Answered without reaching a client: `noClient`, `unsupported` (the controller didn't list
    /// the kind), or `noAnswer` (the controller left as it was being sent).
    case notSent
    /// Sent to the controller; no `received` yet (or, for `open/1`, no answer yet).
    case delivered
    /// The controller said `received` and the server sent `proceed`; no `done` yet.
    case received
    /// The controller answered: `done`, `declined`, `unsupported`, or `opened` for `open/1`.
    case answered
    /// Withdrawn by the server: `reason` is `callerGone`, `controlMoved` or `detached`.
    case cancelled
    /// Timed out: `noAnswer` before `received`, `pending` after; `reason` is `timedOut`.
    case expired
    case unknown(String)

    public static let allCases: [ClientRequestStage] = [.notSent, .delivered, .received, .answered, .cancelled, .expired]

    public var rawValue: String {
        switch self {
        case .notSent: "notSent"
        case .delivered: "delivered"
        case .received: "received"
        case .answered: "answered"
        case .cancelled: "cancelled"
        case .expired: "expired"
        case .unknown(let value): value
        }
    }

    /// Whether the request is over.
    public var isFinal: Bool {
        switch self {
        case .delivered, .received: false
        default: true
        }
    }
}

/// One stage a request reached, and when.
public struct ClientRequestStep: Codable, Sendable, Equatable {
    public var stage: ClientRequestStage
    public var at: Date

    public init(stage: ClientRequestStage, at: Date) {
        self.stage = stage
        self.at = at
    }
}

/// One client request, as `ClientRequestState` keeps it: the request id the client saw, the kind
/// or token, the stages so far and, once it is over, the answer the requester got.
public struct ClientRequestRecord: Codable, Sendable, Equatable {
    public var id: String
    /// `batty/1`, `open/1`.
    public var kind: String
    /// The latest of `steps`.
    public var stage: ClientRequestStage
    /// The answer the requester got, as `belfry request --json` reports it; nil while in flight.
    public var answer: ClientRequestAnswer?
    /// Whether the controller said `received`.
    public var received: Bool
    /// `timedOut`, `callerGone`, `controlMoved` or `detached`.
    public var reason: String?
    /// With `unsupported`: the controller's `app`, else its device or local client name.
    public var app: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// Every stage reached, in order.
    public var steps: [ClientRequestStep]

    public init(id: String, kind: String, stage: ClientRequestStage, answer: ClientRequestAnswer? = nil, received: Bool = false,
                reason: String? = nil, app: String? = nil, createdAt: Date, updatedAt: Date, steps: [ClientRequestStep]) {
        self.id = id
        self.kind = kind
        self.stage = stage
        self.answer = answer
        self.received = received
        self.reason = reason
        self.app = app
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.steps = steps
    }
}
