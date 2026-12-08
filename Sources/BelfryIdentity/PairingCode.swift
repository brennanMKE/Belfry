// PairingCode.swift

import CryptoKit
import Foundation

/// The short code both screens show during pairing. It is derived from both key pins and both
/// nonces, so a machine in the middle (which must present its own keys to each side) makes the
/// two screens show different codes.
public enum PairingCode {
    public static let digits = 6

    public static func derive(serverPin: KeyPin, clientPin: KeyPin, serverNonce: Data, clientNonce: Data) -> String {
        var input = Data("belfry-pairing-v1".utf8)
        for part in [Data(serverPin.hex.utf8), Data(clientPin.hex.utf8), serverNonce, clientNonce] {
            var length = UInt32(part.count).bigEndian
            input.append(Data(bytes: &length, count: 4))
            input.append(part)
        }
        let hash = Array(SHA256.hash(data: input))
        let value = hash.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let modulus = (0..<digits).reduce(UInt64(1)) { result, _ in result * 10 }
        let code = String(value % modulus)
        return String(repeating: "0", count: digits - code.count) + code
    }

    public static func makeNonce() -> Data {
        Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
    }
}
