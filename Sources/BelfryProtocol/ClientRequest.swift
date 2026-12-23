// ClientRequest.swift

import Foundation

/// Client requests (issue 0168): a process in a terminal asks the client in control of that
/// terminal to do something on the user's screen. Each kind is a versioned token, listed by the
/// server in `ServerInfo.capabilities` and by a controller in its `/v1/stream` attach
/// (`ClientAdvertisement`); the server sends a request only to a controller that listed its token.
/// `open/1` (open an http or https link) is Belfry's own; a client defines its own kinds
/// (`batty/1`, issue 0187, `ClientKindRequests`), which travel on the same frames.
public enum ClientRequestToken {
    /// Open an http or https link on the client (`OpenLink`).
    public static let open = "open/1"
    /// The tokens this build sends.
    public static let all = [open]
}

/// What a controller says it accepts when it attaches: `accept=open/1,...` and `app=Batty/1.7.0`
/// on `/v1/stream` (`BelfryPaths.accept`, `BelfryPaths.app`). Unknown tokens are kept and ignored,
/// malformed ones dropped; `app` is self-reported and only ever shown to people.
public struct ClientAdvertisement: Sendable, Hashable {
    public static let maxTokens = 16
    public static let maxTokenBytes = 32
    public static let maxAppBytes = 64

    public var accepts: [String]
    /// The client's own name and version (`Batty/1.7.0`), for "update to at least X" messages.
    public var app: String?

    public init(accepts: [String] = [], app: String? = nil) {
        self.accepts = accepts
        self.app = app
    }

    public func accepts(_ token: String) -> Bool { accepts.contains(token) }

    public var queryItems: [(name: String, value: String)] {
        (accepts.isEmpty ? [] : [(BelfryPaths.accept, accepts.joined(separator: ","))])
            + (app.map { [(BelfryPaths.app, $0)] } ?? [])
    }

    /// The advertisement in a `/v1/stream` query. Never fails: an attach is never refused over it.
    public static func parse(_ query: [String: String]) -> ClientAdvertisement {
        let tokens = (query[BelfryPaths.accept] ?? "").split(separator: ",").map(String.init).filter(isValidToken)
        var seen = Set<String>()
        let accepts = tokens.filter { seen.insert($0).inserted }.prefix(maxTokens)
        var app = query[BelfryPaths.app].map(DisplayText.oneLine) ?? ""
        while app.utf8.count > maxAppBytes { app.removeLast() }
        return ClientAdvertisement(accepts: Array(accepts), app: app.isEmpty ? nil : app)
    }

    /// 1 to 32 bytes of `[a-z0-9._+-]` with one `/` before the major version.
    public static func isValidToken(_ token: String) -> Bool {
        guard (1...maxTokenBytes).contains(token.utf8.count) else { return false }
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, parts[1].allSatisfy(\.isNumber) else { return false }
        return parts[0].unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || "._+-".unicodeScalars.contains($0) }
    }
}

/// The rules for an `open/1` link, applied by the server and again by the client: it parses, its
/// scheme is `http` or `https` (any case), it has a host, it carries no user or password
/// (`https://bank.example@evil.example/`), it has no spaces or control characters, and it is at
/// most `maxBytes` UTF-8 bytes. Problems never quote the link, so they are safe to log.
public enum OpenLink {
    public static let maxBytes = 2048
    public static let schemes: Set<String> = ["http", "https"]

    /// Why `url` may not be opened, or nil.
    public static func problem(with url: String) -> String? {
        if url.isEmpty { return "the link is empty" }
        if url.utf8.count > maxBytes { return "the link is longer than \(maxBytes) bytes" }
        if url.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || DisplayText.isUnsafe($0) }) {
            return "the link has spaces or control characters"
        }
        guard let components = URLComponents(string: url), let scheme = components.scheme else {
            return "the link isn't a URL"
        }
        guard schemes.contains(scheme.lowercased()) else { return "only http and https links can be opened" }
        if components.user != nil || components.password != nil { return "the link names a user or password" }
        guard let host = components.host, !host.isEmpty else { return "the link has no host" }
        return nil
    }

    public static func isAllowed(_ url: String) -> Bool { problem(with: url) == nil }

    /// The scheme and host only, for logs: a path or query can carry a token.
    public static func logSummary(_ url: String) -> String {
        guard let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased() else { return "an unparsable link" }
        return "\(scheme)://\(LogText.name(host).dropFirst().dropLast())"
    }
}

/// Server → controller (`StreamFrame.clientRequest`): a request with an id to answer. JSON;
/// fields are only added within a token, and a client ignores those it doesn't know.
///
/// A client kind (issue 0187) sends the same id up to three times: the request (`body`,
/// `requester`, `wait`), then `proceed: true` once the server took its `received`, or
/// `cancelled: true` with a `reason` when the request is withdrawn. Only a client that listed
/// the kind is sent these fields.
public struct ClientRequest: Codable, Sendable, Hashable {
    /// Echoed in the `ClientRequestReply`.
    public var id: String
    /// The token the request belongs to (`open/1`, `batty/1`), always one the controller listed.
    public var token: String
    /// `open/1`: the link to open, already checked by `OpenLink`; the client checks it again.
    public var url: String?
    /// A client kind: the caller's body, the original UTF-8 as a JSON string, unread by Belfry.
    /// Untrusted: anything in the terminal can send it.
    public var body: String?
    /// A client kind: who asked.
    public var requester: ClientRequester?
    /// A client kind: seconds the client has after `received` to answer `done`.
    public var wait: Int?
    /// The server took this request's `received`: the client may act on it now, and not before.
    public var proceed: Bool?
    /// The server withdrew this request; the client stops asking and does nothing.
    public var cancelled: Bool?
    /// With `cancelled`: `callerGone` or `timedOut`.
    public var reason: ClientRequestCancelReason?

    public init(id: String, token: String, url: String? = nil, body: String? = nil, requester: ClientRequester? = nil,
                wait: Int? = nil, proceed: Bool? = nil, cancelled: Bool? = nil, reason: ClientRequestCancelReason? = nil) {
        self.id = id
        self.token = token
        self.url = url
        self.body = body
        self.requester = requester
        self.wait = wait
        self.proceed = proceed
        self.cancelled = cancelled
        self.reason = reason
    }
}

/// What a controller answers a `ClientRequest` with (`StreamFrame.clientReply`). JSON.
public struct ClientRequestReply: Codable, Sendable, Hashable {
    public var id: String
    /// `open/1`: `opened`, `declined` or `unsupported`; anything else counts as `declined`.
    /// A client kind: `received`, then `done`; or `unsupported` or `declined` instead of
    /// `received`.
    public var answer: ClientRequestAnswer
    /// A client kind's `done`: its answer, the original UTF-8 as a JSON string, at most
    /// `ClientKindRequests.maxBodyBytes`.
    public var body: String?

    public init(id: String, answer: ClientRequestAnswer, body: String? = nil) {
        self.id = id
        self.answer = answer
        self.body = body
    }
}

/// The answer to a client request, as the requester gets it, and what a controller replies.
public enum ClientRequestAnswer: BelfryOpenEnum {
    /// `open/1`: the client did it (opened the link).
    case opened
    /// The user, or the client's per-host setting, said no.
    case declined
    /// The controller doesn't accept the token (it didn't list it, or can't do this one).
    case unsupported
    /// No client controls the terminal.
    case noClient
    /// The controller didn't answer in time (`ClientRequestLimits.answerTimeout`), or detached
    /// first. For a client kind: it never said `received`, so nothing was done.
    case noAnswer
    /// A client kind, from the controller: it has the request and will answer (issue 0187).
    case received
    /// A client kind, from the controller: its answer, in `body`.
    case done
    /// A client kind, to the requester: received but not answered within `wait`, or the
    /// controller detached; whether it acted isn't known.
    case pending
    case unknown(String)

    public static let allCases: [ClientRequestAnswer] = [.opened, .declined, .unsupported, .noClient, .noAnswer,
                                                         .received, .done, .pending]

    public var rawValue: String {
        switch self {
        case .opened: "opened"
        case .declined: "declined"
        case .unsupported: "unsupported"
        case .noClient: "noClient"
        case .noAnswer: "noAnswer"
        case .received: "received"
        case .done: "done"
        case .pending: "pending"
        case .unknown(let value): value
        }
    }
}

/// `POST /v1/local/terminals/{id}/open` (`BelfryLocalPaths.open`).
public struct OpenLinkRequest: Codable, Sendable, Equatable {
    public var url: String

    public init(url: String) {
        self.url = url
    }
}

/// The answer to an `OpenLinkRequest` (always 200 once the request was valid and allowed).
public struct OpenLinkResponse: Codable, Sendable, Equatable {
    public var answer: ClientRequestAnswer
    /// The token asked for (`open/1`).
    public var token: String
    /// With `unsupported`: the controller's self-reported app (`Batty/1.7.0`) when it sent one,
    /// else its device or local client name.
    public var client: String?

    public init(answer: ClientRequestAnswer, token: String = ClientRequestToken.open, client: String? = nil) {
        self.answer = answer
        self.token = token
        self.client = client
    }
}
