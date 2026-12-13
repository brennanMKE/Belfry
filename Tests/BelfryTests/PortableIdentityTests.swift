// PortableIdentityTests.swift

@testable import BelfryIdentity
import BelfryProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Security)
import Security
#endif
import Synchronization
import Testing

// Compares the Security and software back ends: Apple platforms only.
#if canImport(Security)
@Suite(.timeLimit(.minutes(1))) struct PortableIdentityTests {
    /// A software key file as `FileDeviceKeyStore` has always written it: 0x01, then the X9.63
    /// private key. Made with openssl for this test; its pin was computed with openssl too
    /// (SHA-256 of the 65-byte public key), so a change to the file format or the pin breaks it.
    static let fixtureKeyFile = Data(hex: "01043525ec6d7a36854b54a26b1e0f06db81ac230fc74f126bcc2fefed19a3961726c283e788b483f61d"
        + "686bc0549ef5bb6cc2017129722a7b22b7b4390ff55c8f5ba64e09bd1b3aebc396d0fb45c82c137386a4575433810b0583402a4f3f"
        + "facbb7")
    static let fixturePin = KeyPin(hex: "f02bb4a65e59cd59ebcc63e332c8402ff76923b16d442446a620615bbf44d7a4")

    static func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "belfry-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func existingSoftwareKeyFileLoadsUnchangedWithTheSamePin() throws {
        let folder = Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "device.key")
        try Self.fixtureKeyFile.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        for protection: FileDeviceKeyStore.Protection in [.preferSecureEnclave, .software] {
            let key = try FileDeviceKeyStore(url: url, protection: protection).loadOrCreate()
            #expect(key.protection == .software)
            #expect(key.signer.publicKeyBytes == Self.fixtureKeyFile.subdata(in: 1..<66))
            #expect(try DeviceIdentity(key: key, name: "mini").pin == Self.fixturePin)
            #expect(try DeviceIdentity(privateKey: key.privateKey, name: "mini").pin == Self.fixturePin)
        }
        #expect(FileManager.default.contents(atPath: url.path) == Self.fixtureKeyFile)

        let software = try FileDeviceKeyStore.softwareSigner(from: Self.fixtureKeyFile)
        #expect(KeyPin(publicKeyBytes: software.publicKeyBytes) == Self.fixturePin)
        #expect(Data([0x01]) + software.x963Representation == Self.fixtureKeyFile)
        let identity = try DeviceIdentity(signer: software, name: "mini")
        #expect(identity.pin == Self.fixturePin)
        #expect(try KeyPin(certificateDER: identity.certificateDER) == Self.fixturePin)
    }

    @Test func bothBackEndsBuildTheSameCertificate() throws {
        let software = try FileDeviceKeyStore.softwareSigner(from: Self.fixtureKeyFile)
        let secKey = SecKeyDeviceSigner(privateKey: try DeviceIdentity.secKey(software))
        #expect(secKey.publicKeyBytes == software.publicKeyBytes)
        #expect(secKey.protection == .software)

        let serial = SelfSignedCertificate.randomSerial()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let tbs = try SelfSignedCertificate.toBeSigned(publicKeyBytes: software.publicKeyBytes, commonName: "mini",
                                                       notBefore: date, validFor: SelfSignedCertificate.defaultValidity,
                                                       serial: serial)
        for signer in [software, secKey] as [any DeviceSigner] {
            let der = try SelfSignedCertificate.makeDER(publicKeyBytes: signer.publicKeyBytes, commonName: "mini",
                                                        notBefore: date, validFor: SelfSignedCertificate.defaultValidity,
                                                        serial: serial, sign: signer.signature(for:))
            let (signed, signature) = try #require(Self.split(certificate: der))
            #expect(signed == Data(tbs))
            #expect(Self.verify(signature, of: signed, publicKey: software.publicKeyBytes))
            #expect(SecCertificateCreateWithData(nil, der as CFData) != nil)
            #expect(try KeyPin(certificateDER: der) == Self.fixturePin)
            #expect(SelfSignedCertificate.p256PublicKeyBytes(certificateDER: der) == software.publicKeyBytes)
        }
    }

    @Test func certificateParserAgreesWithSecurity() throws {
        let identity = try DeviceIdentity.ephemeral(name: "book")
        let bytes = try #require(SelfSignedCertificate.p256PublicKeyBytes(certificateDER: identity.certificateDER))
        #expect(bytes == identity.publicKeyBytes)
        #expect(KeyPin(publicKeyBytes: bytes) == (try KeyPin(certificateDER: identity.certificateDER)))
        #expect(SelfSignedCertificate.p256PublicKeyBytes(certificateDER: Data([0x30, 0x03, 0x02, 0x01, 0x01])) == nil)
        #expect(SelfSignedCertificate.p256PublicKeyBytes(certificateDER: identity.certificateDER.dropLast()) == nil)
        #expect(SelfSignedCertificate.p256PublicKeyBytes(certificateDER: identity.certificateDER + Data([0])) == nil)
    }

    @Test func signaturesVerifyFromEitherBackEnd() throws {
        let software = try FileDeviceKeyStore.softwareSigner(from: Self.fixtureKeyFile)
        let secKey = try DeviceIdentity.secKey(software)
        let message = Data("belfry".utf8)
        for signer in [software, SecKeyDeviceSigner(privateKey: secKey)] as [any DeviceSigner] {
            let signature = try signer.signature(for: message)
            #expect(Self.verify(signature, of: message, publicKey: software.publicKeyBytes))
            #expect(!Self.verify(signature, of: Data("other".utf8), publicKey: software.publicKeyBytes))
        }
    }

    @Test func softwareIdentityGivesKeyMaterialForOpenSSL() throws {
        let software = try FileDeviceKeyStore.softwareSigner(from: Self.fixtureKeyFile)
        let identity = try DeviceIdentity(signer: software, name: "yoyo")
        let pkcs8 = try #require(identity.privateKeyPKCS8DER)
        #expect(try P256.Signing.PrivateKey(derRepresentation: pkcs8).x963Representation == software.x963Representation)
        let pem = try #require(identity.pemBundle)
        let parts = pem.components(separatedBy: "-----END CERTIFICATE-----\n")
        #expect(parts.count == 2)
        let certificateBase64 = parts[0].replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
            .replacingOccurrences(of: "\n", with: "")
        #expect(Data(base64Encoded: certificateBase64) == identity.certificateDER)
        #expect(try P256.Signing.PrivateKey(pemRepresentation: parts[1]).x963Representation == software.x963Representation)

        #expect(try DeviceIdentity.ephemeral(name: "mac").pemBundle == nil)
    }

    /// The tbsCertificate and the signature of a certificate built by `SelfSignedCertificate`.
    /// Checks an X9.62 DER signature by the P-256 key whose X9.63 bytes are `publicKey`.
    static func verify(_ signature: Data, of message: Data, publicKey: Data) -> Bool {
        guard let key = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        return key.isValidSignature(parsed, for: message)
    }

    static func split(certificate der: Data) -> (Data, Data)? {
        func element(_ bytes: [UInt8], at offset: Int) -> (start: Int, end: Int)? {
            guard offset + 1 < bytes.count else { return nil }
            var length = Int(bytes[offset + 1])
            var start = offset + 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                length = bytes[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
                start += count
            }
            return (start, start + length)
        }
        let bytes = [UInt8](der)
        guard let outer = element(bytes, at: 0), let tbs = element(bytes, at: outer.start),
              let algorithm = element(bytes, at: tbs.end), let bits = element(bytes, at: algorithm.end),
              bytes[algorithm.end] == 0x03, bytes[bits.start] == 0x00 else { return nil }
        return (Data(bytes[outer.start..<tbs.end]), Data(bytes[(bits.start + 1)..<bits.end]))
    }
}
#endif

@Suite struct BelfryLoggerTests {
    @Test func redactsLikeOSLog() {
        let lines = Mutex<[String]>([])
        let logger = BelfryLogger(subsystem: "co.sstools.Belfry", category: "test") { line in
            lines.withLock { $0.append(line) }
        }
        let name = "secret"
        let count = 3
        logger.notice("opened \(name, privacy: .public) with \(count) of \(name)")
        logger.error("code \(name, privacy: .private) pid \(count, privacy: .private) ok \(true)")
        logger.info("two\nlines")
        logger.debug("dropped \(name, privacy: .public)")
        #expect(lines.withLock { $0 } == [
            "[co.sstools.Belfry:test] notice: opened secret with 3 of <private>\n",
            "[co.sstools.Belfry:test] error: code <private> pid <private> ok true\n",
            "[co.sstools.Belfry:test] info: two lines\n",
        ])
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}
