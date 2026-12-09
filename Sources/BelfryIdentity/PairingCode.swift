// PairingCode.swift

import CryptoKit
import Foundation
import Security

/// The short code both screens show during pairing. It is derived from both key pins and both
/// nonces, so a machine in the middle (which must present its own keys to each side) makes the
/// two screens show different codes.
public enum PairingCode {
    public static let digits = 6
    public static let nonceLength = 32

    public static func derive(serverPin: KeyPin, clientPin: KeyPin, serverNonce: Data, clientNonce: Data) -> String {
        let input = transcript(label: "belfry-pairing-v1", serverPin: serverPin, clientPin: clientPin,
                               serverNonce: serverNonce, clientNonce: clientNonce)
        let hash = Array(SHA256.hash(data: input))
        let value = hash.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let modulus = (0..<digits).reduce(UInt64(1)) { result, _ in result * 10 }
        let code = String(value % modulus)
        return String(repeating: "0", count: digits - code.count) + code
    }

    public static func makeNonce() -> Data {
        Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
    }

    /// What the client sends before it sees the server's nonce.
    public static func commitment(to nonce: Data) -> Data {
        Data(SHA256.hash(data: nonce))
    }

    /// The bytes the client signs to prove it holds the key it asked to pair.
    public static func proofMessage(serverPin: KeyPin, clientPin: KeyPin, serverNonce: Data, clientNonce: Data) -> Data {
        transcript(label: "belfry-pairing-proof-v1", serverPin: serverPin, clientPin: clientPin,
                   serverNonce: serverNonce, clientNonce: clientNonce)
    }

    public static func sign(_ message: Data, with privateKey: SecKey) -> Data? {
        SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, message as CFData, nil) as Data?
    }

    /// Checks an X9.62 signature by the P-256 key whose X9.63 bytes are `publicKey`.
    public static func verify(_ signature: Data, of message: Data, publicKey: Data) -> Bool {
        guard publicKey.count == 65, publicKey.first == 0x04 else { return false }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 256,
        ]
        guard let key = SecKeyCreateWithData(publicKey as CFData, attributes as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256, message as CFData, signature as CFData, nil)
    }

    private static func transcript(label: String, serverPin: KeyPin, clientPin: KeyPin,
                                   serverNonce: Data, clientNonce: Data) -> Data {
        var input = Data(label.utf8)
        for part in [Data(serverPin.hex.utf8), Data(clientPin.hex.utf8), serverNonce, clientNonce] {
            var length = UInt32(part.count).bigEndian
            input.append(Data(bytes: &length, count: 4))
            input.append(part)
        }
        return input
    }
}
