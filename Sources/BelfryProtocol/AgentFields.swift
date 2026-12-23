// AgentFields.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// What a hosted process is attached to: a PTY, or stdin, stdout and stderr pipes for a
/// headless program. Servers that can't host pipes refuse them at create.
public enum TerminalKind: BelfryOpenEnum {
    case terminal
    case pipe
    /// A kind this build doesn't know, from a newer peer.
    case unknown(String)

    public static let allCases: [TerminalKind] = [.terminal, .pipe]

    public var rawValue: String {
        switch self {
        case .terminal: "terminal"
        case .pipe: "pipe"
        case .unknown(let value): value
        }
    }
}

/// Who may attach as controller.
public enum ControllerPolicy: BelfryOpenEnum {
    /// Any client allowed to control the terminal; a new controller demotes the current one.
    case any
    /// Only the creator. A device creator is recognised by its key; a local creator by its client
    /// name and the process's control secret.
    case creatorOnly
    /// A policy this build doesn't know, from a newer peer; treated as the strictest
    /// (`creatorOnly`) wherever it is enforced or shown.
    case unknown(String)

    public static let allCases: [ControllerPolicy] = [.any, .creatorOnly]

    public var rawValue: String {
        switch self {
        case .any: "any"
        case .creatorOnly: "creatorOnly"
        case .unknown(let value): value
        }
    }

    /// Only the creator may control it: `creatorOnly`, and any policy this build doesn't know.
    public var restrictsControlToCreator: Bool { self != .any }
}

/// Who created a process. Replaces `TerminalOwner`; nil on `TerminalInfo` means unknown (the
/// server's own user, from before creators were recorded).
public enum TerminalCreator: Sendable, Hashable, Codable {
    /// A same-user client on the server's Mac (`batty`, `kolo`, `browser`). Self-declared, so a
    /// label that stops mistakes, not a credential.
    case local(client: String)
    /// A paired device, identified by the key it connected with.
    case device(name: String, keyHash: String)
    /// A creator type this build doesn't know, from a newer peer; encodes back as just its
    /// `type`. It matches no client: never the caller, never the controller.
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey { case type, client, deviceName, keyHash }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "local":
            self = .local(client: try container.decode(String.self, forKey: .client))
        case "device":
            self = .device(name: try container.decode(String.self, forKey: .deviceName),
                           keyHash: try container.decode(String.self, forKey: .keyHash))
        case let other:
            self = .unknown(type: other)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local(let client):
            try container.encode("local", forKey: .type)
            try container.encode(client, forKey: .client)
        case .device(let name, let keyHash):
            try container.encode("device", forKey: .type)
            try container.encode(name, forKey: .deviceName)
            try container.encode(keyHash, forKey: .keyHash)
        case .unknown(let type):
            try container.encode(type, forKey: .type)
        }
    }

    /// The device's key hash for a device creator.
    public var keyHash: String? {
        if case .device(_, let keyHash) = self { keyHash } else { nil }
    }

    /// The client name for a local creator.
    public var localClient: String? {
        if case .local(let client) = self { client } else { nil }
    }

    /// Local client names follow the label key rules.
    public static func isValidLocalClient(_ name: String) -> Bool {
        TerminalLabels.isValidKey(name)
    }
}

/// String key/value pairs set at create and updated only on the local tier. Keys are
/// `[a-z0-9._-]`, 1 to 64 bytes; values up to 256 bytes; at most 32 labels.
public enum TerminalLabels {
    public static let maxCount = 32
    public static let maxKeyBytes = 64
    public static let maxValueBytes = 256

    public static func isValidKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        return (1...maxKeyBytes).contains(bytes.count) && bytes.allSatisfy { byte in
            (0x61...0x7a).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x2e || byte == 0x5f || byte == 0x2d
        }
    }

    /// Why `labels` is invalid, or nil when it is valid.
    public static func problem(with labels: [String: String]) -> String? {
        if labels.count > maxCount { return "at most \(maxCount) labels" }
        for (key, value) in labels.sorted(by: { $0.key < $1.key }) {
            if !isValidKey(key) { return "label key \(key.debugDescription) must be 1 to \(maxKeyBytes) bytes of [a-z0-9._-]" }
            if value.utf8.count > maxValueBytes { return "label \(key) is longer than \(maxValueBytes) bytes" }
        }
        return nil
    }

    /// Parses one `key=value` filter or assignment; the value may be empty or contain `=`.
    public static func parse(_ pair: String) -> (key: String, value: String)? {
        guard let equals = pair.firstIndex(of: "=") else { return nil }
        let key = String(pair[..<equals])
        guard isValidKey(key) else { return nil }
        return (key, String(pair[pair.index(after: equals)...]))
    }

    /// Whether `labels` has every pair in `filter` (filters AND together).
    public static func matches(_ labels: [String: String], _ filter: [String: String]) -> Bool {
        filter.allSatisfy { labels[$0.key] == $0.value }
    }
}

/// Plain strings a client attaches to a terminal (issue 0109), separate from labels: set at create
/// and added or removed later by anyone who may change the terminal. Each tag follows the label
/// key rules (`[a-z0-9._-]`, 1 to 64 bytes); at most 32. A set: kept unique and sorted.
public enum TerminalTags {
    public static let maxCount = 32
    public static let maxBytes = TerminalLabels.maxKeyBytes

    public static func isValid(_ tag: String) -> Bool {
        TerminalLabels.isValidKey(tag)
    }

    /// Why `tags` is invalid, or nil when it is valid. Repeats count once.
    public static func problem(with tags: [String]) -> String? {
        let unique = normalized(tags)
        if unique.count > maxCount { return "at most \(maxCount) tags" }
        if let bad = unique.first(where: { !isValid($0) }) {
            return "tag \(bad.debugDescription) must be 1 to \(maxBytes) bytes of [a-z0-9._-]"
        }
        return nil
    }

    /// Unique and sorted.
    public static func normalized(_ tags: some Sequence<String>) -> [String] {
        Set(tags).sorted()
    }

    /// `tags` after removing `remove`, then adding `add`.
    public static func applying(add: [String], remove: [String], to tags: [String]) -> [String] {
        normalized(Set(tags).subtracting(remove).union(add))
    }

    /// Whether `tags` has every tag in `filter` (filters AND together).
    public static func matches(_ tags: [String], _ filter: [String]) -> Bool {
        Set(filter).isSubset(of: tags)
    }
}

/// Free text naming a terminal's purpose (issue 0110), shown in place of its title: 1 to 256
/// bytes of UTF-8 on one line, without control characters (and without U+2028 or U+2029).
public enum TerminalDescription {
    public static let maxBytes = 256

    public static func isValid(_ description: String) -> Bool {
        problem(with: description) == nil
    }

    /// Why `description` is invalid, or nil when it is valid.
    public static func problem(with description: String) -> String? {
        guard (1...maxBytes).contains(description.utf8.count) else {
            return "a description is 1 to \(maxBytes) bytes of UTF-8"
        }
        let breaks = description.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }
        return breaks ? "a description is one line without control characters" : nil
    }
}

public enum AttentionLevel: BelfryOpenEnum {
    case none, question, approval, review
    /// A level this build doesn't know, from a newer peer. A client shows it as needing attention.
    case unknown(String)

    public static let allCases: [AttentionLevel] = [.none, .question, .approval, .review]

    public var rawValue: String {
        switch self {
        case .none: "none"
        case .question: "question"
        case .approval: "approval"
        case .review: "review"
        case .unknown(let value): value
        }
    }
}

/// Whether a process needs a person, and why in one line. Posted only on the local tier.
public struct TerminalAttention: Codable, Sendable, Hashable {
    public static let maxReasonBytes = 256

    public var level: AttentionLevel
    public var reason: String?

    public init(level: AttentionLevel = .none, reason: String? = nil) {
        self.level = level
        self.reason = reason
    }

    public static let none = TerminalAttention()

    /// Why this is invalid, or nil.
    public var problem: String? {
        if !level.isKnown { return "attention level must be none, question, approval or review" }
        guard let reason else { return nil }
        if reason.utf8.count > Self.maxReasonBytes { return "attention reason is longer than \(Self.maxReasonBytes) bytes" }
        if reason.contains(where: \.isNewline) { return "attention reason must be one line" }
        return nil
    }
}

/// An opaque, schema-tagged blob a local process posts about a process (agent state, say).
/// Defined by its producers and consumers; Belfry stores and relays it and never reads `body`.
public struct TerminalStatus: Codable, Sendable, Hashable {
    public static let maxSchemaBytes = 64
    public static let maxBodyBytes = 16 * 1024

    /// Names the body's format and version, e.g. `agora.agent/1`.
    public var schema: String
    /// Usually JSON; never parsed by Belfry.
    public var body: String

    public init(schema: String, body: String) {
        self.schema = schema
        self.body = body
    }

    public var problem: String? {
        if schema.isEmpty || schema.utf8.count > Self.maxSchemaBytes { return "status schema must be 1 to \(Self.maxSchemaBytes) bytes" }
        if body.utf8.count > Self.maxBodyBytes { return "status body is longer than \(Self.maxBodyBytes) bytes" }
        return nil
    }
}

/// The payload of a `status` frame: the full current attention and status, not a change.
public struct TerminalStatusReport: Codable, Sendable, Hashable {
    public var attention: TerminalAttention
    public var status: TerminalStatus?

    public init(attention: TerminalAttention = .none, status: TerminalStatus? = nil) {
        self.attention = attention
        self.status = status
    }
}

/// Which per-process secret something needs. The control secret also does what the status
/// secret does.
public enum SecretScope: BelfryOpenEnum {
    /// Input, signals, labels and controller attach on a `creatorOnly` process.
    case control
    /// Attention and status for that one process.
    case status
    /// A scope this build doesn't know, from a newer peer; it satisfies nothing.
    case unknown(String)

    public static let allCases: [SecretScope] = [.control, .status]

    public var rawValue: String {
        switch self {
        case .control: "control"
        case .status: "status"
        case .unknown(let value): value
        }
    }

    public func satisfies(_ needed: SecretScope) -> Bool {
        switch self {
        case .control: needed.isKnown
        case .status: needed == .status
        case .unknown: false
        }
    }
}

/// A per-process secret. Its description is redacted so it can't end up in a log by accident;
/// read `value` only to hand it to the process or its creator.
public struct ProcessSecret: Sendable, Hashable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init(value: String) {
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        value = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    /// 32 random bytes, base64url without padding.
    public static func generate() -> ProcessSecret {
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let text = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return ProcessSecret(value: text)
    }

    /// Constant-time comparison: both sides are hashed to equal length first, so neither the
    /// length nor the first differing byte shows in the timing.
    public func matches(_ candidate: String) -> Bool {
        let a = SHA256.hash(data: Data(value.utf8))
        let b = SHA256.hash(data: Data(candidate.utf8))
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
}

/// The two secrets of one process, returned only to its creator and never in `TerminalInfo`,
/// frames or logs.
public struct ProcessSecrets: Sendable, Hashable, Codable {
    public var control: ProcessSecret
    public var status: ProcessSecret

    public init(control: ProcessSecret, status: ProcessSecret) {
        self.control = control
        self.status = status
    }

    public static func generate() -> ProcessSecrets {
        ProcessSecrets(control: .generate(), status: .generate())
    }

    /// Which secret `candidate` is, compared in constant time against both.
    public func scope(of candidate: String) -> SecretScope? {
        let control = control.matches(candidate)
        let status = status.matches(candidate)
        return control ? .control : status ? .status : nil
    }

    public func secret(_ scope: SecretScope) -> ProcessSecret {
        scope == .control ? control : status
    }
}

/// What `POST /v1/terminals` returns: the terminal's fields, plus `secrets` for the creator.
/// Decodes as a `TerminalInfo` for clients that ignore `secrets`; reads through to it here.
@dynamicMemberLookup
public struct CreatedTerminal: Sendable, Equatable, Codable {
    public var terminal: TerminalInfo
    public var secrets: ProcessSecrets
    /// The creator's usage including this terminal; nil from servers older than limits.
    public var usage: TerminalUsage?

    public init(terminal: TerminalInfo, secrets: ProcessSecrets, usage: TerminalUsage? = nil) {
        self.terminal = terminal
        self.secrets = secrets
        self.usage = usage
    }

    public subscript<T>(dynamicMember keyPath: KeyPath<TerminalInfo, T>) -> T {
        terminal[keyPath: keyPath]
    }

    private enum CodingKeys: String, CodingKey { case secrets, usage }

    public init(from decoder: any Decoder) throws {
        terminal = try TerminalInfo(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        secrets = try container.decode(ProcessSecrets.self, forKey: .secrets)
        usage = try container.decodeIfPresent(TerminalUsage.self, forKey: .usage)
    }

    public func encode(to encoder: any Encoder) throws {
        try terminal.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(secrets, forKey: .secrets)
        try container.encodeIfPresent(usage, forKey: .usage)
    }
}

/// Environment variables a process may be given at spawn.
public enum BelfryEnvironment {
    /// The process's own id.
    public static let terminalID = "BELFRY_TERMINAL_ID"
    /// The status secret, when the creator exports it (the default).
    public static let statusSecret = "BELFRY_STATUS_SECRET"
    /// The control secret, only when the creator exports it.
    public static let controlSecret = "BELFRY_CONTROL_SECRET"
    /// The local tier's socket, for the `belfry` CLI. A host sets it in the base environment of
    /// the shells and local creates it starts; a local create's own value wins.
    public static let socket = "BELFRY_SOCKET"
    /// `TerminalInfo.number` (issue 0143), for `belfry control <n>` from another machine.
    public static let terminalNumber = "BELFRY_TERMINAL_NUMBER"
    /// The server's name as clients see it (`ServerInfo.name`), set by the host (issue 0143).
    public static let host = "BELFRY_HOST"

    public static func name(for scope: SecretScope) -> String {
        scope == .control ? controlSecret : statusSecret
    }
}

/// HTTP headers on Belfry requests.
public enum BelfryHeaders {
    /// A per-process secret (either one) on a local-tier request or stream upgrade. Never in a
    /// query string, which proxies and logs keep.
    public static let secret = "Belfry-Secret"
    /// The caller's self-declared local client name (`batty`, `kolo`) on a local-tier request: who
    /// it creates processes as, and who `creatorOnly` checks against. A label, not a credential.
    public static let client = "Belfry-Client"
}
