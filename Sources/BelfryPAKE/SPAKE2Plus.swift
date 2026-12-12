// SPAKE2Plus.swift

// CCryptoBoringSSL is swift-crypto's vendored BoringSSL. It is not a product of swift-crypto; it is
// importable because SwiftPM exposes the module maps of transitive C targets. This is the one file
// that imports it, and only for BoringSSL's EC_POINT and BIGNUM API, so all curve arithmetic is
// BoringSSL's. See docs/design/pairing-pin.md ("The choice") for the risk and the fallback.
// Implementation-only, not `internal`: a debug or -enable-testing build makes clients load a module's
// internal imports, and on Linux any client that also sees the system OpenSSL (PhotonHTTP's COpenSSL,
// CNGTCP2) then fails on the clashing struct definitions. swift-crypto imports it the same way.
@_implementationOnly import CCryptoBoringSSL
import Crypto
import Foundation

/// SPAKE2+ (RFC 9383), ciphersuite P256-SHA256-HKDF-SHA256-HMAC-SHA256, with the RFC's M and N.
/// Scalars are 32-byte big-endian values in [0, n); points are 65-byte uncompressed SEC1.
package enum SPAKE2Plus {
    static let pointLength = 65
    static let scalarLength = 32
    /// Each half of the w0s || w1s input is reduced mod n; 40 bytes keeps the bias under 2^-64.
    static let wideScalarLength = 40

    static let m = Data(hex: "02886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497333d8fa12f")
    static let n = Data(hex: "03d8bbd6c639c62937b04d997f38c3770719c629d7014d49a24b4f98baa1292b49")

    package enum Failure: Error, Equatable {
        case invalidPoint
        case invalidScalar
        case library
    }

    package struct Keys: Sendable {
        package let main: Data
        package let confirmP: SymmetricKey
        package let confirmV: SymmetricKey
        package let shared: SymmetricKey
        /// MAC(K_confirmP, shareV), sent by the prover.
        package let proverConfirmation: Data
        /// MAC(K_confirmV, shareP), sent by the verifier.
        package let verifierConfirmation: Data
    }

    /// Reduces a big-endian integer mod n.
    static func reduce(_ bytes: Data) throws(Failure) -> Data {
        let value = try BigNum(bytes)
        let reduced = try BigNum()
        guard let context = CCryptoBoringSSL_BN_CTX_new() else { throw .library }
        defer { CCryptoBoringSSL_BN_CTX_free(context) }
        guard CCryptoBoringSSL_BN_nnmod(reduced.pointer, value.pointer, CCryptoBoringSSL_EC_GROUP_get0_order(group), context) == 1 else {
            throw .library
        }
        return try reduced.bytes()
    }

    /// A uniformly random scalar in [1, n).
    static func randomScalar() throws(Failure) -> Data {
        let value = try BigNum()
        guard CCryptoBoringSSL_BN_rand_range_ex(value.pointer, 1, CCryptoBoringSSL_EC_GROUP_get0_order(group)) == 1 else {
            throw .library
        }
        return try value.bytes()
    }

    /// L = w1*P, the verifier's registration record.
    package static func registrationRecord(w1: Data) throws(Failure) -> Data {
        let result = try Point()
        let scalar = try BigNum(scalar: w1)
        guard CCryptoBoringSSL_EC_POINT_mul(group, result.pointer, scalar.pointer, nil, nil, nil) == 1 else { throw .library }
        return try result.bytes()
    }

    /// shareP = X = x*P + w0*M.
    package static func proverShare(x: Data, w0: Data) throws(Failure) -> Data {
        try share(ephemeral: x, w0: w0, blind: m)
    }

    /// shareV = Y = y*P + w0*N.
    package static func verifierShare(y: Data, w0: Data) throws(Failure) -> Data {
        try share(ephemeral: y, w0: w0, blind: n)
    }

    /// The prover's Z = x*(Y - w0*N) and V = w1*(Y - w0*N). The cofactor of P-256 is 1.
    package static func proverSecrets(x: Data, w0: Data, w1: Data, shareV: Data) throws(Failure) -> (z: Data, v: Data) {
        let unblinded = try unblind(shareV, w0: w0, blind: n)
        return (try multiply(unblinded, by: x), try multiply(unblinded, by: w1))
    }

    /// The verifier's Z = y*(X - w0*M) and V = y*L.
    package static func verifierSecrets(y: Data, w0: Data, registrationRecord: Data, shareP: Data) throws(Failure) -> (z: Data, v: Data) {
        let unblinded = try unblind(shareP, w0: w0, blind: m)
        let record = try Point(registrationRecord)
        return (try multiply(unblinded, by: y), try multiply(record, by: y))
    }

    package static func transcript(context: Data, idProver: Data, idVerifier: Data, shareP: Data, shareV: Data,
                           z: Data, v: Data, w0: Data) throws(Failure) -> Data {
        let parts = [context, idProver, idVerifier, try Point(m).bytes(), try Point(n).bytes(), shareP, shareV, z, v, w0]
        return parts.reduce(into: Data()) { $0.appendLengthPrefixed($1) }
    }

    package static func keySchedule(transcript: Data, shareP: Data, shareV: Data) -> Keys {
        let main = SymmetricKey(data: SHA256.hash(data: transcript))
        let confirmation = HKDF<SHA256>.deriveKey(inputKeyMaterial: main, info: Data("ConfirmationKeys".utf8),
                                                  outputByteCount: 64)
        let bytes = confirmation.withUnsafeBytes { Data($0) }
        let confirmP = SymmetricKey(data: bytes.prefix(32))
        let confirmV = SymmetricKey(data: bytes.suffix(32))
        let shared = HKDF<SHA256>.deriveKey(inputKeyMaterial: main, info: Data("SharedKey".utf8), outputByteCount: 32)
        return Keys(main: main.withUnsafeBytes { Data($0) }, confirmP: confirmP, confirmV: confirmV, shared: shared,
                    proverConfirmation: Data(HMAC<SHA256>.authenticationCode(for: shareV, using: confirmP)),
                    verifierConfirmation: Data(HMAC<SHA256>.authenticationCode(for: shareP, using: confirmV)))
    }

    private static var group: OpaquePointer { CCryptoBoringSSL_EC_group_p256() }

    private static func share(ephemeral: Data, w0: Data, blind: Data) throws(Failure) -> Data {
        let result = try Point()
        let blindPoint = try Point(blind)
        let e = try BigNum(scalar: ephemeral)
        let w = try BigNum(scalar: w0)
        guard CCryptoBoringSSL_EC_POINT_mul(group, result.pointer, e.pointer, blindPoint.pointer, w.pointer, nil) == 1 else {
            throw .library
        }
        return try result.bytes()
    }

    /// share - w0*blind, after checking that the peer's share is a valid point.
    private static func unblind(_ share: Data, w0: Data, blind: Data) throws(Failure) -> Point {
        guard share.count == pointLength, share.first == 0x04 else { throw .invalidPoint }
        let peer = try Point(share)
        let blindPoint = try Point(blind)
        let offset = try Point()
        let w = try BigNum(scalar: w0)
        guard CCryptoBoringSSL_EC_POINT_mul(group, offset.pointer, nil, blindPoint.pointer, w.pointer, nil) == 1,
              CCryptoBoringSSL_EC_POINT_invert(group, offset.pointer, nil) == 1 else { throw .library }
        let result = try Point()
        guard CCryptoBoringSSL_EC_POINT_add(group, result.pointer, peer.pointer, offset.pointer, nil) == 1 else { throw .library }
        guard CCryptoBoringSSL_EC_POINT_is_at_infinity(group, result.pointer) == 0 else { throw .invalidPoint }
        return result
    }

    private static func multiply(_ point: Point, by scalar: Data) throws(Failure) -> Data {
        let result = try Point()
        let s = try BigNum(scalar: scalar)
        guard CCryptoBoringSSL_EC_POINT_mul(group, result.pointer, nil, point.pointer, s.pointer, nil) == 1 else { throw .library }
        return try result.bytes()
    }

    private final class BigNum {
        let pointer: UnsafeMutablePointer<BIGNUM>

        init() throws(Failure) {
            guard let pointer = CCryptoBoringSSL_BN_new() else { throw .library }
            self.pointer = pointer
        }

        convenience init(_ bytes: Data) throws(Failure) {
            try self.init()
            let ok = bytes.withUnsafeBytes { buffer in
                CCryptoBoringSSL_BN_bin2bn(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, pointer) != nil
            }
            guard ok else { throw .library }
        }

        /// A scalar in [1, n).
        convenience init(scalar bytes: Data) throws(Failure) {
            guard bytes.count == SPAKE2Plus.scalarLength else { throw .invalidScalar }
            try self.init(bytes)
            guard CCryptoBoringSSL_BN_is_zero(pointer) == 0,
                  CCryptoBoringSSL_BN_cmp(pointer, CCryptoBoringSSL_EC_GROUP_get0_order(SPAKE2Plus.group)) < 0 else {
                throw .invalidScalar
            }
        }

        func bytes() throws(Failure) -> Data {
            var out = Data(count: SPAKE2Plus.scalarLength)
            let ok = out.withUnsafeMutableBytes { buffer in
                CCryptoBoringSSL_BN_bn2bin_padded(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, pointer) == 1
            }
            guard ok else { throw .library }
            return out
        }

        deinit { CCryptoBoringSSL_BN_clear_free(pointer) }
    }

    private final class Point {
        let pointer: OpaquePointer

        init() throws(Failure) {
            guard let pointer = CCryptoBoringSSL_EC_POINT_new(SPAKE2Plus.group) else { throw .library }
            self.pointer = pointer
        }

        /// A peer's point: SEC1 on the curve (BoringSSL checks), and not the identity.
        convenience init(_ encoded: Data) throws(Failure) {
            try self.init()
            guard encoded.count == SPAKE2Plus.pointLength || encoded.count == 33 else { throw .invalidPoint }
            let ok = encoded.withUnsafeBytes { buffer in
                CCryptoBoringSSL_EC_POINT_oct2point(SPAKE2Plus.group, pointer, buffer.bindMemory(to: UInt8.self).baseAddress,
                                                    buffer.count, nil) == 1
            }
            guard ok, CCryptoBoringSSL_EC_POINT_is_at_infinity(SPAKE2Plus.group, pointer) == 0 else { throw .invalidPoint }
        }

        func bytes() throws(Failure) -> Data {
            var out = Data(count: SPAKE2Plus.pointLength)
            let written = out.withUnsafeMutableBytes { buffer in
                CCryptoBoringSSL_EC_POINT_point2oct(SPAKE2Plus.group, pointer, POINT_CONVERSION_UNCOMPRESSED,
                                                    buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, nil)
            }
            guard written == SPAKE2Plus.pointLength else { throw .library }
            return out
        }

        deinit { CCryptoBoringSSL_EC_POINT_free(pointer) }
    }
}

extension Data {
    /// RFC 9383's len(x) || x: an 8-byte little-endian length, then the bytes.
    mutating func appendLengthPrefixed(_ part: Data) {
        var length = UInt64(part.count).littleEndian
        Swift.withUnsafeBytes(of: &length) { append(contentsOf: $0) }
        append(part)
    }

    init(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex, let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
