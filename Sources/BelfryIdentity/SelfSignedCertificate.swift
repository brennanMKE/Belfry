// SelfSignedCertificate.swift

import Foundation
import Security

/// Builds a minimal self-signed X.509 v3 certificate for a P-256 key. Peers trust only the key
/// (`KeyPin`), so the certificate carries just what TLS stacks require: a subject, a validity
/// window, the key, and digitalSignature key usage. The private key may be non-exportable (a
/// Secure Enclave or Keychain key); only `SecKeyCreateSignature` is used.
public enum SelfSignedCertificate {
    public enum Error: Swift.Error, Equatable {
        case noPublicKey
        case keyNotExportable
        case notP256
        case signingFailed(String)
        case invalidCertificate
    }

    public static func make(privateKey: SecKey, commonName: String, notBefore: Date = Date(),
                            validFor: TimeInterval = 20 * 365 * 24 * 3600) throws(Error) -> SecCertificate {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else { throw .noPublicKey }
        guard let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw .keyNotExportable }
        guard point.count == 65, point.first == 0x04 else { throw .notP256 }

        var serial = (0..<16).map { _ in UInt8.random(in: 0...255) }
        serial[0] = serial[0] & 0x7F | 0x01
        let name = DER.sequence([DER.set([DER.sequence([DER.oid(OID.commonName), DER.utf8String(commonName)])])])
        let spki = DER.sequence([
            DER.sequence([DER.oid(OID.ecPublicKey), DER.oid(OID.prime256v1)]),
            DER.bitString([UInt8](point)),
        ])
        // keyUsage digitalSignature: bit 0 set, 7 unused bits.
        let keyUsage = DER.sequence([
            DER.oid(OID.keyUsage), DER.boolean(true), DER.octetString(DER.tlv(0x03, [0x07, 0x80])),
        ])
        let algorithm = DER.sequence([DER.oid(OID.ecdsaWithSHA256)])
        let tbs = DER.sequence([
            DER.tlv(0xA0, DER.integer([0x02])),
            DER.integer(serial),
            algorithm,
            name,
            DER.sequence([DER.time(notBefore), DER.time(notBefore.addingTimeInterval(validFor))]),
            name,
            spki,
            DER.tlv(0xA3, DER.sequence([keyUsage])),
        ])
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256,
                                                    Data(tbs) as CFData, &error) as Data? else {
            throw .signingFailed(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        let der = DER.sequence([tbs, algorithm, DER.bitString([UInt8](signature))])
        guard let certificate = SecCertificateCreateWithData(nil, Data(der) as CFData) else { throw .invalidCertificate }
        return certificate
    }
}

enum OID {
    static let commonName = "2.5.4.3"
    static let keyUsage = "2.5.29.15"
    static let ecPublicKey = "1.2.840.10045.2.1"
    static let prime256v1 = "1.2.840.10045.3.1.7"
    static let ecdsaWithSHA256 = "1.2.840.10045.4.3.2"
}

enum DER {
    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var out = [tag]
        if content.count < 0x80 {
            out.append(UInt8(content.count))
        } else {
            var length = content.count
            var bytes: [UInt8] = []
            while length > 0 {
                bytes.insert(UInt8(length & 0xFF), at: 0)
                length >>= 8
            }
            out.append(0x80 | UInt8(bytes.count))
            out += bytes
        }
        return out + content
    }

    static func sequence(_ elements: [[UInt8]]) -> [UInt8] { tlv(0x30, elements.flatMap { $0 }) }
    static func set(_ elements: [[UInt8]]) -> [UInt8] { tlv(0x31, elements.flatMap { $0 }) }
    static func boolean(_ value: Bool) -> [UInt8] { tlv(0x01, [value ? 0xFF : 0x00]) }
    static func octetString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x04, bytes) }
    static func bitString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x03, [0x00] + bytes) }
    static func utf8String(_ string: String) -> [UInt8] { tlv(0x0C, Array(string.utf8)) }

    /// A non-negative INTEGER from big-endian bytes.
    static func integer(_ bytes: [UInt8]) -> [UInt8] {
        var trimmed = Array(bytes.drop { $0 == 0 })
        if trimmed.isEmpty { trimmed = [0] }
        if trimmed[0] & 0x80 != 0 { trimmed.insert(0, at: 0) }
        return tlv(0x02, trimmed)
    }

    static func oid(_ dotted: String) -> [UInt8] {
        let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
        var out = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var chunk = [UInt8(arc & 0x7F)]
            var rest = arc >> 7
            while rest > 0 {
                chunk.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
                rest >>= 7
            }
            out += chunk
        }
        return tlv(0x06, out)
    }

    /// UTCTime through 2049, GeneralizedTime after (RFC 5280 §4.1.2.5).
    static func time(_ date: Date) -> [UInt8] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = c.year!
        let rest = [c.month!, c.day!, c.hour!, c.minute!, c.second!].map { String(format: "%02d", $0) }.joined()
        if year < 2050 {
            return tlv(0x17, Array((String(format: "%02d", year % 100) + rest + "Z").utf8))
        }
        return tlv(0x18, Array((String(format: "%04d", year) + rest + "Z").utf8))
    }
}
