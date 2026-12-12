// KeyPin.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Security)
import Security
#endif

/// The trust anchor for a paired peer: SHA-256 of its public key's external representation
/// (X9.63, 65 bytes, for the P-256 keys Belfry uses). Certificates are self-signed, so
/// hostnames, expiry and issuers are never checked; only the key is.
public struct KeyPin: Hashable, Sendable, Codable, CustomStringConvertible {
    public let hex: String

    public init(hex: String) {
        self.hex = hex.lowercased()
    }

    public init(publicKeyBytes: Data) {
        self.hex = SHA256.hash(data: publicKeyBytes).map { String(format: "%02x", $0) }.joined()
    }

    public enum Error: Swift.Error, Equatable {
        case notACertificate
        case noPublicKey
        case keyNotExportable
    }

    #if canImport(Security)
    public init(publicKey: SecKey) throws(Error) {
        guard let bytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw .keyNotExportable
        }
        self.init(publicKeyBytes: bytes)
    }

    /// From a DER certificate, as TLS verify callbacks deliver the leaf.
    public init(certificateDER: Data) throws(Error) {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw .notACertificate
        }
        guard let key = SecCertificateCopyKey(certificate) else { throw .noPublicKey }
        try self.init(publicKey: key)
    }
    #else
    /// From a DER certificate, as TLS verify callbacks deliver the leaf. Only P-256 keys, the
    /// only kind Belfry makes, give a pin here.
    public init(certificateDER: Data) throws(Error) {
        guard let bytes = SelfSignedCertificate.p256PublicKeyBytes(certificateDER: certificateDER) else {
            throw .notACertificate
        }
        self.init(publicKeyBytes: bytes)
    }
    #endif

    public var description: String { hex }
}
