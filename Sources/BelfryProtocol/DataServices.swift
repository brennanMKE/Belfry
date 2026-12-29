// DataServices.swift

import Foundation

/// The data services a server can offer on `/v1/connect`, by name. Belfry offers data about the
/// machine, never views; any client may use them.
///
/// Units are fixed for every service payload, in every version:
/// - sizes and memory are bytes (`DataBytes`);
/// - a process's CPU is percent of one core (`ProcessCPUPercent`), so it may exceed 100;
/// - the host aggregate and each core are 0 to 100 (`HostPercent`);
/// - times are ISO 8601 (`Date` through `BelfryJSON`, whole seconds; log records use `LogTime`,
///   ISO 8601 in UTC to the microsecond);
/// - lists arrive in a stable order (processes by pid, git entries in git's order); clients sort.
///
/// Within a major version fields are only added and are optional, and a decoder ignores fields it
/// doesn't know. A field a platform can't measure is absent there.
public enum DataServiceName {
    public static let host = "host"
    public static let processes = "processes"
    public static let git = "git"
    public static let files = "files"
    public static let logs = "logs"
    public static let terminals = "terminals"
    /// The mounted volumes and their space (issue 0172, `VolumesService`).
    public static let volumes = "volumes"
    /// The permission prompts open on a Mac's screen (issue 0278, `PromptsService`).
    public static let prompts = "prompts"
    /// The document store (issue 0182, `DocumentsService`).
    public static let documents = "documents"
    /// Designed, not served yet.
    public static let run = "run"
}

/// The query dialects of `logs/1`, which the server names in its capability (`logs/1+macos`) and
/// a `LogQuery` names as its one key.
public enum LogDialect {
    /// An NSPredicate string for `/usr/bin/log`.
    public static let macOS = "macos"
    /// `journalctl -o json` matches.
    public static let journald = "journald"
}

/// Bytes, for sizes and memory.
public typealias DataBytes = UInt64
/// Percent of one core for one process, over the last interval; it may exceed 100.
public typealias ProcessCPUPercent = Double
/// 0 to 100, for the host aggregate and each core.
public typealias HostPercent = Double

/// One entry of `ServerInfo.capabilities` and `DataHello.capabilities`: `name/major`, with an
/// optional `+dialect` (`host/1`, `logs/1+macos`). A client ignores names it doesn't know and
/// entries it can't parse.
public struct DataCapability: Sendable, Hashable, Codable, CustomStringConvertible {
    public var name: String
    public var major: Int
    public var dialect: String?

    public init(name: String, major: Int, dialect: String? = nil) {
        self.name = name
        self.major = major
        self.dialect = dialect
    }

    /// Nil when `string` isn't `name/major[+dialect]` with a non-empty name and dialect made of
    /// lowercase letters, digits and `-`, and a positive decimal major.
    public init?(_ string: String) {
        let (head, dialect): (Substring, Substring?) = {
            guard let plus = string.firstIndex(of: "+") else { return (Substring(string), nil) }
            return (string[..<plus], string[string.index(after: plus)...])
        }()
        let parts = head.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, Self.isToken(parts[0]),
              !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let major = Int(parts[1]), major > 0 else { return nil }
        if let dialect, !Self.isToken(dialect) { return nil }
        self.init(name: String(parts[0]), major: major, dialect: dialect.map(String.init))
    }

    public var description: String {
        "\(name)/\(major)" + (dialect.map { "+\($0)" } ?? "")
    }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = DataCapability(raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "not name/major[+dialect]"))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private static func isToken(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }
}

extension Sequence where Element == String {
    /// The entries that parse as capabilities; the rest are skipped.
    public var dataCapabilities: [DataCapability] { compactMap(DataCapability.init) }
}

extension Sequence where Element == DataCapability {
    /// The capability for `name` at `major`, if offered.
    public func capability(_ name: String, major: Int) -> DataCapability? {
        first { $0.name == name && $0.major == major }
    }
}

extension ServerInfo {
    /// `capabilities` parsed; empty when the server sent none.
    public var dataCapabilities: [DataCapability] { (capabilities ?? []).dataCapabilities }
}

/// Any JSON value: the `params` of an open or request and the value of a response. A service
/// decodes its own typed params from it with `decode(_:)`.
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count <= JSONNesting.maxDepth else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "nests deeper than \(JSONNesting.maxDepth) levels"))
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// `value` as JSON, through `BelfryJSON` (so dates are ISO 8601).
    public init<T: Encodable>(encoding value: T) throws {
        self = try BelfryJSON.decoder().decode(JSONValue.self, from: BelfryJSON.encoder().encode(value))
    }

    /// This value as `type`, through `BelfryJSON`.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try BelfryJSON.decoder().decode(type, from: BelfryJSON.encoder().encode(self))
    }
}
