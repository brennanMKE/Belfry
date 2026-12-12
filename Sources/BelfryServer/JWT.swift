// JWT.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
import CryptoExtras
#endif
import Foundation
#if canImport(Security)
import Security
#endif

public enum JWTAlgorithm: String, Sendable, CaseIterable {
    case es256 = "ES256"
    case rs256 = "RS256"
}

/// A compact JWS (`header.payload.signature`), parsed but not yet trusted: `JWK.verifies`
/// checks the signature, `AccountBinding` the claims.
public struct JWT: Sendable {
    public struct Header: Sendable, Equatable {
        public var algorithm: String
        public var keyID: String?
    }

    /// The registered claims Belfry reads. Times are seconds since 1970 in the token.
    public struct Claims: Sendable, Equatable {
        public var issuer: String?
        public var subject: String?
        public var audience: [String]
        public var authorizedParty: String?
        public var expiresAt: Date?
        public var notBefore: Date?
        public var issuedAt: Date?
        public var authTime: Date?
    }

    /// Larger tokens are refused before any parsing.
    public static let maximumLength = 16 * 1024

    public let header: Header
    public let claims: Claims
    /// The bytes the signature covers: the first two segments as sent.
    public let signingInput: Data
    public let signature: Data

    public init(compact: String) throws(AccountError) {
        guard compact.utf8.count <= Self.maximumLength else { throw .malformedToken }
        let parts = compact.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = Data(base64URL: parts[0]),
              let payloadData = Data(base64URL: parts[1]),
              let signature = Data(base64URL: parts[2]),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let algorithm = header["alg"] as? String else {
            throw .malformedToken
        }
        self.header = Header(algorithm: algorithm, keyID: header["kid"] as? String)
        let audience: [String]
        switch payload["aud"] {
        case let one as String: audience = [one]
        case let many as [Any]: audience = many.compactMap { $0 as? String }
        default: audience = []
        }
        func date(_ name: String) throws(AccountError) -> Date? {
            guard let value = payload[name] else { return nil }
            guard let number = value as? NSNumber, !Self.isBoolean(value) else { throw .malformedToken }
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        self.claims = Claims(issuer: payload["iss"] as? String, subject: payload["sub"] as? String, audience: audience,
                             authorizedParty: payload["azp"] as? String, expiresAt: try date("exp"),
                             notBefore: try date("nbf"), issuedAt: try date("iat"), authTime: try date("auth_time"))
        self.signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        self.signature = signature
    }

    /// Whether a JSONSerialization value is a JSON `true` or `false`, which bridges to NSNumber.
    private static func isBoolean(_ value: Any) -> Bool {
        #if canImport(Darwin)
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        // Untested off Apple platforms, like account binding there.
        return type(of: value) == Bool.self || (value as? NSNumber).map { String(cString: $0.objCType) == "c" } == true
        #endif
    }
}

/// One public key from an issuer's JWKS: P-256 (`ES256`) or RSA of at least 2048 bits
/// (`RS256`). Keys of other types, curves or uses are skipped when the set is parsed.
public struct JWK: @unchecked Sendable {
    public enum Key {
        case p256(P256.Signing.PublicKey)
        #if canImport(Security)
        case rsa(SecKey)
        #else
        case rsa(_RSA.Signing.PublicKey)
        #endif
    }

    public let keyID: String?
    /// The key's `alg`, when the set names one.
    public let algorithm: String?
    public let key: Key

    public var keyAlgorithm: JWTAlgorithm {
        switch key {
        case .p256: .es256
        case .rsa: .rs256
        }
    }

    /// The keys in a JWKS document that Belfry can use. Throws when it isn't a JWKS at all.
    public static func set(from data: Data) throws(AccountError) -> [JWK] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = object["keys"] as? [[String: Any]] else {
            throw .malformedKeySet
        }
        return keys.compactMap(JWK.init(json:))
    }

    init?(json: [String: Any]) {
        if let use = json["use"] as? String, use != "sig" { return nil }
        keyID = json["kid"] as? String
        algorithm = json["alg"] as? String
        switch json["kty"] as? String {
        case "EC":
            guard json["crv"] as? String == "P-256",
                  let x = (json["x"] as? String).flatMap({ Data(base64URL: $0) }), x.count == 32,
                  let y = (json["y"] as? String).flatMap({ Data(base64URL: $0) }), y.count == 32,
                  let key = try? P256.Signing.PublicKey(rawRepresentation: x + y) else { return nil }
            self.key = .p256(key)
        case "RSA":
            guard let modulus = (json["n"] as? String).flatMap({ Data(base64URL: $0) }),
                  let exponent = (json["e"] as? String).flatMap({ Data(base64URL: $0) }),
                  let key = Self.rsaKey(modulus: modulus, exponent: exponent),
                  Self.bits(of: key) >= 2048 else { return nil }
            self.key = .rsa(key)
        default:
            return nil
        }
        if let algorithm, algorithm != keyAlgorithm.rawValue { return nil }
    }

    /// Whether this key may check a token signed with `algorithm` and named `keyID`.
    func matches(algorithm: JWTAlgorithm, keyID: String?) -> Bool {
        guard keyAlgorithm == algorithm else { return false }
        guard let keyID else { return true }
        return self.keyID == keyID
    }

    public func verifies(_ token: JWT) -> Bool {
        guard token.header.algorithm == keyAlgorithm.rawValue else { return false }
        switch key {
        case .p256(let key):
            guard let signature = try? P256.Signing.ECDSASignature(rawRepresentation: token.signature) else { return false }
            return key.isValidSignature(signature, for: token.signingInput)
        case .rsa(let key):
            #if canImport(Security)
            return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, token.signingInput as CFData,
                                         token.signature as CFData, nil)
            #else
            return key.isValidSignature(_RSA.Signing.RSASignature(rawRepresentation: token.signature),
                                        for: token.signingInput, padding: .insecurePKCS1v1_5)
            #endif
        }
    }

    #if canImport(Security)
    /// An RSA public key from its modulus and exponent, through PKCS #1 `RSAPublicKey` DER.
    static func rsaKey(modulus: Data, exponent: Data) -> SecKey? {
        let der = DER.sequence(DER.integer(modulus) + DER.integer(exponent))
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil)
    }

    static func bits(of key: SecKey) -> Int { SecKeyGetBlockSize(key) * 8 }
    #else
    static func rsaKey(modulus: Data, exponent: Data) -> _RSA.Signing.PublicKey? {
        try? _RSA.Signing.PublicKey(n: modulus, e: exponent)
    }

    static func bits(of key: _RSA.Signing.PublicKey) -> Int { key.keySizeInBits }
    #endif
}

private enum DER {
    static func integer(_ bytes: Data) -> [UInt8] {
        var value = Array(bytes.drop { $0 == 0 })
        if value.isEmpty || value[0] & 0x80 != 0 { value.insert(0, at: 0) }
        return [0x02] + length(value.count) + value
    }

    static func sequence(_ content: [UInt8]) -> [UInt8] {
        [0x30] + length(content.count) + content
    }

    static func length(_ count: Int) -> [UInt8] {
        guard count >= 0x80 else { return [UInt8(count)] }
        var bytes: [UInt8] = []
        var remaining = count
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }
}

extension Data {
    init?(base64URL text: some StringProtocol) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard !base64.contains("=") else { return nil }
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}
