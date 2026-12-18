// Limits.swift

import Foundation

/// Why a process was created, as its creator says. Client-asserted: Belfry can't check it, so it
/// only picks which limit a create counts against (agents have a lower one inside the creator's).
/// A value this build doesn't know decodes as `agent`, the stricter of the two.
public enum TerminalPurpose: String, Codable, Sendable, CaseIterable {
    /// A person typing into it.
    case interactive
    /// Started by or for a program (an agent, a build).
    case agent

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TerminalPurpose(rawValue: raw) ?? .agent
    }
}

/// Which limit refused a create.
public enum LimitScope: BelfryOpenEnum {
    /// The creator's running terminals: per paired device, or per local client name on the local
    /// tier and in the browser UI.
    case device
    /// The creator's running `agent` terminals, a sub-limit inside `device`.
    case agent
    /// Every running terminal on the server.
    case server
    /// A limit this build doesn't know, from a newer server.
    case unknown(String)

    public static let allCases: [LimitScope] = [.device, .agent, .server]

    public var rawValue: String {
        switch self {
        case .device: "device"
        case .agent: "agent"
        case .server: "server"
        case .unknown(let value): value
        }
    }
}

/// Running terminals on the whole server.
public struct ServerUsage: Codable, Sendable, Equatable {
    public var active: Int
    public var limit: Int

    public init(active: Int, limit: Int) {
        self.active = active
        self.limit = limit
    }
}

/// What the calling creator has used of its limits, plus the server-wide total. Per creator
/// (paired device, or local client name), never per process: an agent can't see what each other
/// process on its Mac used.
public struct TerminalUsage: Codable, Sendable, Equatable {
    /// This creator's running terminals; ended ones don't count.
    public var active: Int
    public var activeLimit: Int
    /// This creator's running `agent` terminals.
    public var agentActive: Int
    public var agentLimit: Int
    /// Creates allowed right now: the smaller of this creator's and the server's rate buckets.
    public var createsRemaining: Int
    /// Seconds until this creator's bucket gains its next create; 0 when it is full.
    public var refillSeconds: Int
    public var server: ServerUsage

    public init(active: Int, activeLimit: Int, agentActive: Int, agentLimit: Int, createsRemaining: Int,
                refillSeconds: Int, server: ServerUsage) {
        self.active = active
        self.activeLimit = activeLimit
        self.agentActive = agentActive
        self.agentLimit = agentLimit
        self.createsRemaining = createsRemaining
        self.refillSeconds = refillSeconds
        self.server = server
    }
}

/// A create refused for resources. On the wire: `429` with `{error, limit, active, scope, usage}`
/// for a terminal limit, `429` with `{error, retryAfterSeconds, usage}` and `Retry-After` for the
/// create rate, `503 {error: "server at capacity"}` when the provider itself is full. Never 403.
public enum BelfryLimitRefusal: Error, Sendable, Equatable, Codable, CustomStringConvertible {
    case terminalLimit(limit: Int, active: Int, scope: LimitScope, usage: TerminalUsage)
    case rateLimited(retryAfterSeconds: Int, usage: TerminalUsage)
    /// The provider's own ceiling (`ShellProvider.Configuration.maxTerminals`).
    case atCapacity

    public static let terminalLimitMessage = "terminal limit reached"
    public static let rateLimitMessage = "create rate limit"
    public static let atCapacityMessage = "server at capacity"

    public var httpStatus: Int {
        if case .atCapacity = self { 503 } else { 429 }
    }

    /// The body's `BelfryErrorCode`.
    public var code: String {
        switch self {
        case .terminalLimit: BelfryErrorCode.limitReached
        case .rateLimited: BelfryErrorCode.rateLimited
        case .atCapacity: BelfryErrorCode.atCapacity
        }
    }

    public var message: String {
        switch self {
        case .terminalLimit: Self.terminalLimitMessage
        case .rateLimited: Self.rateLimitMessage
        case .atCapacity: Self.atCapacityMessage
        }
    }

    public var description: String {
        switch self {
        case .terminalLimit(let limit, let active, let scope, _): "\(message) (\(DisplayText.oneLine(scope.rawValue)): \(active) of \(limit))"
        case .rateLimited(let seconds, _): "\(message); retry in \(seconds) s"
        case .atCapacity: message
        }
    }

    public var usage: TerminalUsage? {
        switch self {
        case .terminalLimit(_, _, _, let usage), .rateLimited(_, let usage): usage
        case .atCapacity: nil
        }
    }

    private enum CodingKeys: String, CodingKey { case error, code, limit, active, scope, retryAfterSeconds, usage }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let error = try c.decode(String.self, forKey: .error)
        if let scope = try c.decodeIfPresent(LimitScope.self, forKey: .scope) {
            self = .terminalLimit(limit: try c.decode(Int.self, forKey: .limit), active: try c.decode(Int.self, forKey: .active),
                                  scope: scope, usage: try c.decode(TerminalUsage.self, forKey: .usage))
        } else if let seconds = try c.decodeIfPresent(Int.self, forKey: .retryAfterSeconds) {
            self = .rateLimited(retryAfterSeconds: seconds, usage: try c.decode(TerminalUsage.self, forKey: .usage))
        } else if error == Self.atCapacityMessage {
            self = .atCapacity
        } else {
            throw DecodingError.dataCorruptedError(forKey: .error, in: c, debugDescription: "not a limit refusal")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(message, forKey: .error)
        try c.encode(code, forKey: .code)
        switch self {
        case .terminalLimit(let limit, let active, let scope, let usage):
            try c.encode(limit, forKey: .limit)
            try c.encode(active, forKey: .active)
            try c.encode(scope, forKey: .scope)
            try c.encode(usage, forKey: .usage)
        case .rateLimited(let seconds, let usage):
            try c.encode(seconds, forKey: .retryAfterSeconds)
            try c.encode(usage, forKey: .usage)
        case .atCapacity:
            break
        }
    }
}
