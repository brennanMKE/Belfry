// SelfSignedCertificate.swift

import Foundation
#if canImport(Security)
import Security
#endif

/// Builds a minimal self-signed X.509 v3 certificate for a P-256 key. Peers trust only the key
/// (`KeyPin`), so the certificate carries just what TLS stacks require: a subject, a validity
/// window, the key, and digitalSignature key usage. The private key may be non-exportable (a
/// Secure Enclave key); only a signing closure is used.
public enum SelfSignedCertificate {
    public enum Error: Swift.Error, Equatable {
        case noPublicKey
        case keyNotExportable
        case notP256
        case signingFailed(String)
        case invalidCertificate
    }

    public static let defaultValidity: TimeInterval = 20 * 365 * 24 * 3600

    /// The certificate's DER for the P-256 key whose X9.63 public key is `publicKeyBytes`;
    /// `sign` returns the X9.62 DER ECDSA-SHA256 signature of what it is given.
    public static func makeDER(publicKeyBytes: Data, commonName: String, notBefore: Date = Date(),
                               validFor: TimeInterval = defaultValidity,
                               sign: (Data) throws(DeviceSignerError) -> Data) throws(Error) -> Data {
        try makeDER(publicKeyBytes: publicKeyBytes, commonName: commonName, notBefore: notBefore, validFor: validFor,
                    serial: randomSerial(), sign: sign)
    }

    public static func makeDER(signer: any DeviceSigner, commonName: String, notBefore: Date = Date(),
                               validFor: TimeInterval = defaultValidity) throws(Error) -> Data {
        try makeDER(publicKeyBytes: signer.publicKeyBytes, commonName: commonName, notBefore: notBefore,
                    validFor: validFor, sign: signer.signature(for:))
    }

    package static func makeDER(publicKeyBytes point: Data, commonName: String, notBefore: Date, validFor: TimeInterval,
                                serial: [UInt8], sign: (Data) throws(DeviceSignerError) -> Data) throws(Error) -> Data {
        let tbs = try toBeSigned(publicKeyBytes: point, commonName: commonName, notBefore: notBefore,
                                 validFor: validFor, serial: serial)
        let signature: Data
        do { signature = try sign(Data(tbs)) }
        catch { throw .signingFailed(error.reason) }
        return Data(DER.sequence([tbs, signatureAlgorithm, DER.bitString([UInt8](signature))]))
    }

    /// The tbsCertificate: everything but the signature, so deterministic for a fixed serial and date.
    package static func toBeSigned(publicKeyBytes point: Data, commonName: String, notBefore: Date,
                                   validFor: TimeInterval, serial: [UInt8]) throws(Error) -> [UInt8] {
        guard point.count == 65, point.first == 0x04 else { throw .notP256 }
        let name = DER.sequence([DER.set([DER.sequence([DER.oid(OID.commonName), DER.utf8String(commonName)])])])
        let spki = DER.sequence([
            DER.sequence([DER.oid(OID.ecPublicKey), DER.oid(OID.prime256v1)]),
            DER.bitString([UInt8](point)),
        ])
        // keyUsage digitalSignature: bit 0 set, 7 unused bits.
        let keyUsage = DER.sequence([
            DER.oid(OID.keyUsage), DER.boolean(true), DER.octetString(DER.tlv(0x03, [0x07, 0x80])),
        ])
        return DER.sequence([
            DER.tlv(0xA0, DER.integer([0x02])),
            DER.integer(serial),
            signatureAlgorithm,
            name,
            DER.sequence([DER.time(notBefore), DER.time(notBefore.addingTimeInterval(validFor))]),
            name,
            spki,
            DER.tlv(0xA3, DER.sequence([keyUsage])),
        ])
    }

    package static func randomSerial() -> [UInt8] {
        var serial = (0..<16).map { _ in UInt8.random(in: 0...255) }
        serial[0] = serial[0] & 0x7F | 0x01
        return serial
    }

    private static let signatureAlgorithm = DER.sequence([DER.oid(OID.ecdsaWithSHA256)])

    /// The X9.63 public key of a certificate whose key is P-256, read from its
    /// subjectPublicKeyInfo. Nil for anything else. Parsing only: nothing is verified.
    public static func p256PublicKeyBytes(certificateDER: Data) -> Data? {
        var reader = DERReader([UInt8](certificateDER))
        guard var certificate = reader.read(0x30), reader.atEnd,
              var tbs = certificate.read(0x30) else { return nil }
        if tbs.peekTag == 0xA0 { _ = tbs.read(0xA0) }
        guard tbs.read(0x02) != nil, tbs.read(0x30) != nil, tbs.read(0x30) != nil, tbs.read(0x30) != nil,
              tbs.read(0x30) != nil, var spki = tbs.read(0x30),
              var algorithm = spki.read(0x30), var bits = spki.read(0x03), spki.atEnd,
              algorithm.read(0x06)?.bytes == DER.oidContent(OID.ecPublicKey),
              algorithm.read(0x06)?.bytes == DER.oidContent(OID.prime256v1), algorithm.atEnd,
              bits.readByte() == 0x00 else { return nil }
        let point = bits.rest
        guard point.count == 65, point.first == 0x04 else { return nil }
        return Data(point)
    }

    #if canImport(Security)
    public static func make(privateKey: SecKey, commonName: String, notBefore: Date = Date(),
                            validFor: TimeInterval = defaultValidity) throws(Error) -> SecCertificate {
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else { throw .noPublicKey }
        guard let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw .keyNotExportable }
        let signer = SecKeyDeviceSigner(privateKey: privateKey)
        let der = try makeDER(publicKeyBytes: point, commonName: commonName, notBefore: notBefore, validFor: validFor,
                              sign: signer.signature(for:))
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw .invalidCertificate }
        return certificate
    }
    #endif
}

/// Reads DER TLVs (definite lengths only).
struct DERReader {
    private let buffer: [UInt8]
    private var offset: Int

    init(_ bytes: [UInt8]) {
        buffer = bytes
        offset = 0
    }

    var atEnd: Bool { offset == buffer.count }
    var peekTag: UInt8? { atEnd ? nil : buffer[offset] }
    var rest: ArraySlice<UInt8> { buffer[offset...] }
    var bytes: [UInt8] { Array(buffer[offset...]) }

    mutating func readByte() -> UInt8? {
        guard !atEnd else { return nil }
        defer { offset += 1 }
        return buffer[offset]
    }

    /// The content of the next element if its tag is `tag`; nil (and nothing consumed) otherwise.
    mutating func read(_ tag: UInt8) -> DERReader? {
        var cursor = offset
        guard cursor < buffer.count, buffer[cursor] == tag else { return nil }
        cursor += 1
        guard cursor < buffer.count else { return nil }
        var length = Int(buffer[cursor])
        cursor += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, cursor + count <= buffer.count else { return nil }
            length = 0
            for byte in buffer[cursor..<(cursor + count)] { length = length << 8 | Int(byte) }
            cursor += count
        }
        guard length <= buffer.count - cursor else { return nil }
        offset = cursor + length
        return DERReader(Array(buffer[cursor..<(cursor + length)]))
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

    static func oid(_ dotted: String) -> [UInt8] { tlv(0x06, oidContent(dotted)) }

    static func oidContent(_ dotted: String) -> [UInt8] {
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
        return out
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
