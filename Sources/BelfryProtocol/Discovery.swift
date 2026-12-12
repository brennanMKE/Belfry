// Discovery.swift

import Foundation

public enum BelfryDiscovery {
    /// The DNS-SD service type a Belfry server advertises.
    public static let serviceType = "_belfry._tcp"
    /// Hex characters of the server's key hash carried in TXT. A hint for matching a discovered
    /// server to a paired one, never trust: the TLS handshake checks the full `KeyPin`.
    public static let keyHashPrefixLength = 16
}

/// Where to advertise or browse: every interface, or this Mac only (tests, local tools).
public enum DiscoveryScope: Sendable, Hashable {
    case allInterfaces
    case localOnly
}

/// The TXT record of a `_belfry._tcp` service: `txtvers=1`, `pmin`, `pmax` (protocol range),
/// `kh` (key-hash prefix), `variant` (`prod` or `beta`) and `instance` (the `BelfryInstance` tag,
/// issue 0096), and `pairing=pin` when the server offers PIN pairing (issue 0101). Unknown keys are
/// ignored.
public struct BelfryServiceTXT: Sendable, Hashable {
    public var protocolMin: Int
    public var protocolMax: Int
    public var keyHashPrefix: String
    /// Which build serves it; a label only, never trust. A record without `variant` is `.prod`
    /// (servers from before the key); nil is a value this build doesn't know.
    public var variant: BelfryVariant?
    /// Which of the host's named servers it is; a label only, never trust. Nil from servers before
    /// the key, and for a value that isn't a valid tag.
    public var instance: String?
    /// The server offers PIN pairing (`pairing=pin`); a hint for the pairing screen, never trust.
    public var offersPINPairing: Bool

    public init(protocolRange: ClosedRange<Int> = BelfryProtocolVersion.supported, keyHash: String,
                variant: BelfryVariant = .prod, instance: String? = nil, offersPINPairing: Bool = false) {
        self.protocolMin = protocolRange.lowerBound
        self.protocolMax = protocolRange.upperBound
        self.keyHashPrefix = String(keyHash.lowercased().prefix(BelfryDiscovery.keyHashPrefixLength))
        self.variant = variant
        self.instance = instance
        self.offersPINPairing = offersPINPairing
    }

    /// `instance` defaults to the info's; `offersPINPairing` is the info's `pairing.pin` capability.
    public init(info: ServerInfo, variant: BelfryVariant = .prod, instance: String? = nil) {
        self.init(protocolRange: info.protocolRange, keyHash: info.keyHash, variant: variant, instance: instance ?? info.instance,
                  offersPINPairing: info.offers(ServerCapability.pairingPIN))
    }

    public var protocolRange: ClosedRange<Int> { protocolMin...max(protocolMin, protocolMax) }

    /// Whether this client can speak to the advertised server at all.
    public var isCompatible: Bool { BelfryProtocolVersion.negotiate(remote: protocolRange) != nil }

    /// Whether a full key hash (hex) could be this server's. Only a hint.
    public func mayMatch(keyHash: String) -> Bool {
        !keyHashPrefix.isEmpty && keyHash.lowercased().hasPrefix(keyHashPrefix)
    }

    public var pairs: [String: String] {
        var pairs = ["txtvers": "1", "pmin": String(protocolMin), "pmax": String(protocolMax), "kh": keyHashPrefix]
        if let variant { pairs["variant"] = variant.rawValue }
        if let instance { pairs["instance"] = instance }
        if offersPINPairing { pairs["pairing"] = "pin" }
        return pairs
    }

    /// Nil when a required key is missing or malformed.
    public init?(pairs: [String: String]) {
        guard let min = pairs["pmin"].flatMap(Int.init), let max = pairs["pmax"].flatMap(Int.init), min <= max,
              let prefix = pairs["kh"]?.lowercased(), !prefix.isEmpty,
              prefix.count <= 64, prefix.allSatisfy(\.isHexDigit) else { return nil }
        self.protocolMin = min
        self.protocolMax = max
        self.keyHashPrefix = prefix
        self.variant = pairs["variant"].map { BelfryVariant(rawValue: $0.lowercased()) } ?? .prod
        self.instance = pairs["instance"].map { $0.lowercased() }.flatMap { BelfryInstance.isValidTag($0) ? $0 : nil }
        self.offersPINPairing = pairs["pairing"]?.lowercased().split(separator: ",").contains("pin") ?? false
    }

    /// DNS TXT wire format: length-prefixed `key=value` strings, sorted by key.
    public var recordData: Data {
        DNSTXTRecord.encode(pairs)
    }

    public init?(recordData: Data) {
        self.init(pairs: DNSTXTRecord.decode(recordData))
    }
}

/// DNS TXT record data (RFC 6763 section 6) to and from key/value pairs.
public enum DNSTXTRecord {
    public static func encode(_ pairs: [String: String]) -> Data {
        var data = Data()
        for (key, value) in pairs.sorted(by: { $0.key < $1.key }) {
            let entry = Data("\(key)=\(value)".utf8).prefix(255)
            data.append(UInt8(entry.count))
            data.append(entry)
        }
        return data
    }

    /// Keys are case-insensitive and lowercased; the first occurrence of a key wins; a key with
    /// no `=` has an empty value; a truncated entry ends the record.
    public static func decode(_ data: Data) -> [String: String] {
        var pairs: [String: String] = [:]
        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            guard index + length <= bytes.count else { break }
            let entry = bytes[index..<index + length]
            index += length
            guard !entry.isEmpty else { continue }
            let key: String
            let value: String
            if let equals = entry.firstIndex(of: UInt8(ascii: "=")) {
                key = String(decoding: entry[entry.startIndex..<equals], as: UTF8.self)
                value = String(decoding: entry[(equals + 1)...], as: UTF8.self)
            } else {
                key = String(decoding: entry, as: UTF8.self)
                value = ""
            }
            guard !key.isEmpty else { continue }
            let lowered = key.lowercased()
            if pairs[lowered] == nil { pairs[lowered] = value }
        }
        return pairs
    }
}
