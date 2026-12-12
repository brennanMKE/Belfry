// DeviceSigner.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Security)
import Security
#endif

/// A device's P-256 key: it signs (ECDSA with SHA-256, the signature X9.62 DER-encoded) and
/// gives its public key. The private key may be non-exportable (a Secure Enclave key); nothing
/// but `signature(for:)` ever uses it.
public protocol DeviceSigner: Sendable {
    /// The public key, X9.63 (65 bytes, `04 || X || Y`): what `KeyPin` hashes.
    var publicKeyBytes: Data { get }
    var protection: DeviceKeyProtection { get }
    func signature(for message: Data) throws(DeviceSignerError) -> Data
}

public struct DeviceSignerError: Swift.Error, Equatable, CustomStringConvertible {
    public var reason: String

    public init(_ reason: String) {
        self.reason = reason
    }

    public var description: String { reason }
}

/// A P-256 key held in memory: the key file's software kind, and every key on Linux.
public struct SoftwareDeviceSigner: DeviceSigner {
    public let privateKey: P256.Signing.PrivateKey

    public init() {
        privateKey = P256.Signing.PrivateKey()
    }

    public init(privateKey: P256.Signing.PrivateKey) {
        self.privateKey = privateKey
    }

    /// From X9.63 private-key bytes (`04 || X || Y || D`, 97 bytes), the key file's payload.
    public init(x963Representation: Data) throws(DeviceSignerError) {
        do { privateKey = try P256.Signing.PrivateKey(x963Representation: x963Representation) }
        catch { throw DeviceSignerError("not a P-256 private key: \(error)") }
    }

    public var x963Representation: Data { privateKey.x963Representation }

    /// The private key as PKCS#8 DER, for a TLS stack that takes the key itself (OpenSSL on Linux).
    public var pkcs8DER: Data { privateKey.derRepresentation }

    /// The private key as PKCS#8 PEM.
    public var pemRepresentation: String { privateKey.pemRepresentation }

    public var publicKeyBytes: Data { privateKey.publicKey.x963Representation }

    public var protection: DeviceKeyProtection { .software }

    public func signature(for message: Data) throws(DeviceSignerError) -> Data {
        do { return try privateKey.signature(for: message).derRepresentation }
        catch { throw DeviceSignerError("\(error)") }
    }
}

#if canImport(Security)
/// A `SecKey` P-256 private key: a software key or a Secure Enclave token key.
public struct SecKeyDeviceSigner: DeviceSigner, @unchecked Sendable {
    // @unchecked: SecKey is immutable and safe to share.
    public let privateKey: SecKey

    public init(privateKey: SecKey) {
        self.privateKey = privateKey
    }

    public var publicKeyBytes: Data {
        SecKeyCopyPublicKey(privateKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? } ?? Data()
    }

    public var protection: DeviceKeyProtection {
        let attributes = SecKeyCopyAttributes(privateKey) as? [String: Any]
        let inEnclave = (attributes?[kSecAttrTokenID as String] as? String) == (kSecAttrTokenIDSecureEnclave as String)
        return inEnclave ? .secureEnclave : .software
    }

    public func signature(for message: Data) throws(DeviceSignerError) -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256,
                                                    message as CFData, &error) as Data? else {
            throw DeviceSignerError(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        return signature
    }
}
#endif
