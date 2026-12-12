// WebAuthn.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Verifies passkey registrations and sign-ins for one relying party: ES256 only, attestation
/// "none", user verification required. The browser hands over the credential's public key as
/// SPKI (`getPublicKey()`) and the authenticator data (`getAuthenticatorData()`), so no CBOR is
/// parsed; the credential id is still checked against the attested credential data.
public struct WebAuthnRelyingParty: Sendable {
    /// The RP ID: the host name the browser shows, without scheme or port.
    public let id: String
    /// The exact origin pages are served from, e.g. `https://mini.example.ts.net:8446`.
    public let origin: String

    public init(id: String, origin: String) {
        self.id = id
        self.origin = origin
    }

    public enum Failure: Error, Equatable {
        case clientData(String)
        case authenticatorData(String)
        case unsupportedKey
        case badSignature
        case replayedCounter
    }

    public static let es256 = -7

    struct AuthenticatorData {
        var flags: UInt8
        var signCount: UInt32
        var credentialID: Data?
    }

    /// Checks a new credential and returns its public key.
    public func verifyRegistration(clientDataJSON: Data, authenticatorData: Data, publicKeyDER: Data,
                                   algorithm: Int, credentialID: Data, challenge: Data) throws(Failure) -> P256.Signing.PublicKey {
        try checkClientData(clientDataJSON, type: "webauthn.create", challenge: challenge)
        let parsed = try parse(authenticatorData, attested: true)
        guard parsed.credentialID == credentialID else { throw .authenticatorData("credential id mismatch") }
        guard algorithm == Self.es256, let key = try? P256.Signing.PublicKey(derRepresentation: publicKeyDER) else {
            throw .unsupportedKey
        }
        return key
    }

    /// Checks a sign-in assertion and returns the authenticator's new signature counter.
    public func verifyAssertion(clientDataJSON: Data, authenticatorData: Data, signature: Data,
                                publicKey: P256.Signing.PublicKey, challenge: Data, storedSignCount: UInt32) throws(Failure) -> UInt32 {
        try checkClientData(clientDataJSON, type: "webauthn.get", challenge: challenge)
        let parsed = try parse(authenticatorData, attested: false)
        guard let ecdsa = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { throw .badSignature }
        let signed = authenticatorData + Data(SHA256.hash(data: clientDataJSON))
        guard publicKey.isValidSignature(ecdsa, for: signed) else { throw .badSignature }
        // Synced passkeys always report 0; a counter that moves must only move forward.
        if parsed.signCount != 0 || storedSignCount != 0, parsed.signCount <= storedSignCount {
            throw .replayedCounter
        }
        return parsed.signCount
    }

    private struct ClientData: Decodable {
        var type: String
        var challenge: String
        var origin: String
        var crossOrigin: Bool?
    }

    private func checkClientData(_ json: Data, type: String, challenge: Data) throws(Failure) {
        guard let data = try? JSONDecoder().decode(ClientData.self, from: json) else { throw .clientData("unreadable") }
        guard data.type == type else { throw .clientData("wrong type") }
        guard Base64URL.decode(data.challenge) == challenge else { throw .clientData("wrong challenge") }
        guard data.origin == origin else { throw .clientData("wrong origin") }
        guard data.crossOrigin != true else { throw .clientData("cross-origin") }
    }

    private func parse(_ data: Data, attested: Bool) throws(Failure) -> AuthenticatorData {
        let bytes = [UInt8](data)
        guard bytes.count >= 37 else { throw .authenticatorData("too short") }
        guard Data(bytes[0..<32]) == Data(SHA256.hash(data: Data(id.utf8))) else { throw .authenticatorData("wrong RP ID") }
        let flags = bytes[32]
        guard flags & 0x01 != 0 else { throw .authenticatorData("user not present") }
        guard flags & 0x04 != 0 else { throw .authenticatorData("user not verified") }
        let count = bytes[33..<37].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var credentialID: Data?
        if attested {
            guard flags & 0x40 != 0, bytes.count >= 55 else { throw .authenticatorData("no attested credential") }
            let length = Int(bytes[53]) << 8 | Int(bytes[54])
            guard bytes.count >= 55 + length else { throw .authenticatorData("truncated credential id") }
            credentialID = Data(bytes[55..<(55 + length)])
        }
        return AuthenticatorData(flags: flags, signCount: count, credentialID: credentialID)
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}
