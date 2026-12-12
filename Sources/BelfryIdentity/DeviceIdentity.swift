// DeviceIdentity.swift

import Foundation
#if canImport(Security)
import Security
#endif

/// A device's Belfry identity: one P-256 key, presented in a self-signed certificate as both the
/// server certificate and the client certificate. Peers trust only `pin`. The certificate is
/// rebuilt from the key whenever the identity is loaded; nothing but the key needs storing.
/// On Apple platforms it also carries the `SecKey`, `SecCertificate` and `SecIdentity` the TLS
/// and URLSession edges need.
public struct DeviceIdentity: @unchecked Sendable {
    // @unchecked: SecKey, SecCertificate and SecIdentity are immutable and safe to share.
    public let signer: any DeviceSigner
    public let certificateDER: Data
    public let pin: KeyPin
    #if canImport(Security)
    public let privateKey: SecKey
    public let certificate: SecCertificate
    public let secIdentity: SecIdentity
    #endif

    public enum Error: Swift.Error, Equatable {
        case keyCreationFailed(String)
        case certificate(SelfSignedCertificate.Error)
        case pin(KeyPin.Error)
        case identityCreationFailed
        case keychain(Int32)
        case file(String)
        case secureEnclaveUnavailable
    }

    #if canImport(Security)
    public init(privateKey: SecKey, name: String) throws(Error) {
        try self.init(privateKey: privateKey, signer: SecKeyDeviceSigner(privateKey: privateKey), name: name)
    }

    /// A software signer is turned into a `SecKey`; a `SecKeyDeviceSigner` gives its own.
    public init(signer: any DeviceSigner, name: String) throws(Error) {
        if let signer = signer as? SecKeyDeviceSigner {
            try self.init(privateKey: signer.privateKey, signer: signer, name: name)
        } else if let software = signer as? SoftwareDeviceSigner {
            try self.init(privateKey: Self.secKey(software), signer: software, name: name)
        } else {
            throw .keyCreationFailed("a \(type(of: signer)) has no SecKey for TLS")
        }
    }

    private init(privateKey: SecKey, signer: any DeviceSigner, name: String) throws(Error) {
        let certificate: SecCertificate
        do { certificate = try SelfSignedCertificate.make(privateKey: privateKey, commonName: name) }
        catch { throw .certificate(error) }
        guard let identity = SecIdentityCreate(nil, certificate, privateKey) else { throw .identityCreationFailed }
        guard let publicKey = SecCertificateCopyKey(certificate) else { throw .pin(.noPublicKey) }
        do { self.pin = try KeyPin(publicKey: publicKey) }
        catch { throw .pin(error) }
        self.signer = signer
        self.certificateDER = SecCertificateCopyData(certificate) as Data
        self.privateKey = privateKey
        self.certificate = certificate
        self.secIdentity = identity
    }

    static func secKey(_ software: SoftwareDeviceSigner) throws(Error) -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(software.x963Representation as CFData, attributes as CFDictionary, &error) else {
            throw .keyCreationFailed(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        return key
    }
    #else
    public init(signer: any DeviceSigner, name: String) throws(Error) {
        let publicKey = signer.publicKeyBytes
        do { self.certificateDER = try SelfSignedCertificate.makeDER(signer: signer, commonName: name) }
        catch { throw .certificate(error) }
        self.signer = signer
        self.pin = KeyPin(publicKeyBytes: publicKey)
    }
    #endif

    /// The identity for a key a `DeviceKeyStore` loaded.
    public init(key: DeviceKey, name: String) throws(Error) {
        #if canImport(Security)
        try self.init(privateKey: key.privateKey, name: name)
        #else
        try self.init(signer: key.signer, name: name)
        #endif
    }

    /// The public key, X9.63 (65 bytes): what `pin` hashes, and what pairing sends.
    public var publicKeyBytes: Data { signer.publicKeyBytes }

    /// The private key as PKCS#8 DER, for a TLS stack that takes the key itself (OpenSSL on
    /// Linux); nil for a key that can't leave its store (a Secure Enclave or Keychain key).
    public var privateKeyPKCS8DER: Data? { (signer as? SoftwareDeviceSigner)?.pkcs8DER }

    /// The certificate then the private key, PEM, in memory: what PhotonHTTP's Linux
    /// `TLSIdentity(pkcs12:password:)` reads. Nil for a key that can't leave its store.
    public var pemBundle: String? {
        guard let software = signer as? SoftwareDeviceSigner else { return nil }
        return PEM.encode(certificateDER, label: "CERTIFICATE") + software.pemRepresentation + "\n"
    }

    /// A new identity whose key lives only in memory, for tests and short-lived tools.
    public static func ephemeral(name: String) throws(Error) -> DeviceIdentity {
        #if canImport(Security)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: false,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw .keyCreationFailed(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        return try DeviceIdentity(privateKey: key, name: name)
        #else
        return try DeviceIdentity(signer: SoftwareDeviceSigner(), name: name)
        #endif
    }
}

enum PEM {
    static func encode(_ der: Data, label: String) -> String {
        let base64 = der.base64EncodedString()
        var lines: [Substring] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(base64[index..<end])
            index = end
        }
        return "-----BEGIN \(label)-----\n" + lines.joined(separator: "\n") + "\n-----END \(label)-----\n"
    }
}

/// Where a device keeps its key. The key is the device's identity: replacing it means every
/// peer must pair again.
public protocol DeviceKeyStore: Sendable {
    /// The stored key, creating it on first use.
    func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey
    /// Deletes the key. Every peer paired with this device must pair again.
    func delete() throws(DeviceIdentity.Error)
}

/// How a device key is actually protected, for the host's settings and logs.
public enum DeviceKeyProtection: String, Sendable, Codable {
    /// The private key never leaves this Mac's Secure Enclave.
    case secureEnclave
    /// The private key is ordinary memory, protected by where it is stored.
    case software
}

public struct DeviceKey: @unchecked Sendable {
    // @unchecked: SecKey is immutable and safe to share.
    #if canImport(Security)
    public let privateKey: SecKey
    #else
    public let signer: any DeviceSigner
    #endif
    public let protection: DeviceKeyProtection
    /// Why a Secure Enclave key was asked for and a software key made instead; nil otherwise.
    public let fallbackReason: String?

    #if canImport(Security)
    public init(privateKey: SecKey, protection: DeviceKeyProtection, fallbackReason: String? = nil) {
        self.privateKey = privateKey
        self.protection = protection
        self.fallbackReason = fallbackReason
    }

    public var signer: any DeviceSigner { SecKeyDeviceSigner(privateKey: privateKey) }
    #else
    public init(signer: any DeviceSigner, protection: DeviceKeyProtection, fallbackReason: String? = nil) {
        self.signer = signer
        self.protection = protection
        self.fallbackReason = fallbackReason
    }
    #endif
}

#if canImport(Security)
/// The device key as a non-exportable app-data item in the data-protection Keychain, in the
/// Secure Enclave by default. The host needs a keychain access group (a signed app with the
/// keychain-access-groups or application-identifier entitlement and a provisioning profile);
/// for a bare helper executable use `FileDeviceKeyStore`. Never a code-signing identity.
@available(*, deprecated, message: "Untested and needs a provisioning profile; use FileDeviceKeyStore, held only by the gateway process.")
public struct KeychainDeviceKey: DeviceKeyStore {
    public var tag: String
    public var accessGroup: String?
    public var secureEnclave: Bool

    public init(tag: String = "dev.belfry.device-key", accessGroup: String? = nil, secureEnclave: Bool = true) {
        self.tag = tag
        self.accessGroup = accessGroup
        self.secureEnclave = secureEnclave
    }

    public func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey {
        let key: SecKey
        if let stored = try load() { key = stored } else { key = try create() }
        let attributes = SecKeyCopyAttributes(key) as? [String: Any]
        let inEnclave = (attributes?[kSecAttrTokenID as String] as? String) == (kSecAttrTokenIDSecureEnclave as String)
        return DeviceKey(privateKey: key, protection: inEnclave ? .secureEnclave : .software)
    }

    public func load() throws(DeviceIdentity.Error) -> SecKey? {
        var query = baseQuery
        query[kSecReturnRef as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeyGetTypeID() else {
            throw .keychain(status)
        }
        return (result as! SecKey)
    }

    public func delete() throws(DeviceIdentity.Error) {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .keychain(status) }
    }

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private func create() throws(DeviceIdentity.Error) -> SecKey {
        var accessError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                                           secureEnclave ? .privateKeyUsage : [], &accessError) else {
            throw .keyCreationFailed(accessError.map { "\($0.takeRetainedValue())" } ?? "access control")
        }
        var privateAttributes: [String: Any] = [
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrAccessControl as String: access,
        ]
        if let accessGroup { privateAttributes[kSecAttrAccessGroup as String] = accessGroup }
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecUseDataProtectionKeychain as String: true,
            kSecPrivateKeyAttrs as String: privateAttributes,
        ]
        if secureEnclave { attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave }
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw .keyCreationFailed(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        return key
    }
}
#endif
