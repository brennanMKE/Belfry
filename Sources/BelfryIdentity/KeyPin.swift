// KeyPin.swift

import CryptoKit
import Foundation
import Security

/// The trust anchor for a paired peer: SHA-256 of its public key's external representation.
/// Certificates are self-signed, so hostnames, expiry and issuers are never checked; only the
/// key is.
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

    public var description: String { hex }
}
