// OpenEnum.swift

/// A string-valued enum that decodes a value this build doesn't know as `unknown(String)` instead
/// of failing, and encodes it back unchanged, so one new value from a newer peer doesn't fail a
/// whole response ("Compatibility" in docs/batty-integration.md, issue 0163). `allCases` lists the
/// known cases only. `init?(rawValue:)` accepts known values only, for validating input (CLI
/// flags, query parameters, frames); requests a server acts on are decoded with
/// `decodeKnownIfPresent` so an unknown value is still refused.
public protocol BelfryOpenEnum: Codable, Hashable, Sendable, CaseIterable where AllCases == [Self] {
    var rawValue: String { get }
    static func unknown(_ rawValue: String) -> Self
}

extension BelfryOpenEnum {
    public init?(rawValue: String) {
        guard let known = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = known
    }

    /// The known case for `rawValue`, else `unknown(rawValue)`.
    public init(rawOrUnknown rawValue: String) {
        self = Self(rawValue: rawValue) ?? .unknown(rawValue)
    }

    /// False for `unknown`.
    public var isKnown: Bool { Self.allCases.contains(self) }

    public init(from decoder: any Decoder) throws {
        self.init(rawOrUnknown: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension KeyedDecodingContainer {
    /// Decodes `key` and refuses a value this build doesn't know, for requests a server acts on.
    public func decodeKnownIfPresent<T: BelfryOpenEnum>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard let value = try decodeIfPresent(T.self, forKey: key) else { return nil }
        guard value.isKnown else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "unknown \(key.stringValue)")
        }
        return value
    }

    public func decodeKnown<T: BelfryOpenEnum>(_ type: T.Type, forKey key: Key) throws -> T {
        guard let value = try decodeKnownIfPresent(T.self, forKey: key) else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "no \(key.stringValue)"))
        }
        return value
    }

    public func decodeKnown<T: BelfryOpenEnum>(_ type: [T].Type, forKey key: Key) throws -> [T] {
        guard let values = try decodeKnownIfPresent([T].self, forKey: key) else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "no \(key.stringValue)"))
        }
        return values
    }

    /// Decodes an array at `key` and refuses any value this build doesn't know.
    public func decodeKnownIfPresent<T: BelfryOpenEnum>(_ type: [T].Type, forKey key: Key) throws -> [T]? {
        guard let values = try decodeIfPresent([T].self, forKey: key) else { return nil }
        guard values.allSatisfy(\.isKnown) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "unknown \(key.stringValue)")
        }
        return values
    }
}
