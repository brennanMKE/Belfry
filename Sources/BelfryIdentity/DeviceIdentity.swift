// DeviceIdentity.swift

import Foundation
import Security

/// A Mac's Belfry identity: one P-256 key, presented in a self-signed certificate as both the
/// server certificate and the client certificate. Peers trust only `pin`. The certificate is
/// rebuilt from the key whenever the identity is loaded; nothing but the key needs storing.
public struct DeviceIdentity: @unchecked Sendable {
    // @unchecked: SecKey, SecCertificate and SecIdentity are immutable and safe to share.
    public let privateKey: SecKey
    public let certificate: SecCertificate
    public let secIdentity: SecIdentity
    public let pin: KeyPin

    public enum Error: Swift.Error, Equatable {
        case keyCreationFailed(String)
        case certificate(SelfSignedCertificate.Error)
        case pin(KeyPin.Error)
        case identityCreationFailed
        case keychain(OSStatus)
        case file(String)
        case secureEnclaveUnavailable
    }

    public init(privateKey: SecKey, name: String) throws(Error) {
        let certificate: SecCertificate
        do { certificate = try SelfSignedCertificate.make(privateKey: privateKey, commonName: name) }
        catch { throw .certificate(error) }
        guard let identity = SecIdentityCreate(nil, certificate, privateKey) else { throw .identityCreationFailed }
        guard let publicKey = SecCertificateCopyKey(certificate) else { throw .pin(.noPublicKey) }
        do { self.pin = try KeyPin(publicKey: publicKey) }
        catch { throw .pin(error) }
        self.privateKey = privateKey
        self.certificate = certificate
        self.secIdentity = identity
    }

    public var certificateDER: Data { SecCertificateCopyData(certificate) as Data }

    /// The public key, X9.63 (65 bytes): what `pin` hashes, and what pairing sends.
    public var publicKeyBytes: Data {
        SecKeyCopyPublicKey(privateKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? } ?? Data()
    }

    /// A new identity whose key lives only in memory, for tests and short-lived tools.
    public static func ephemeral(name: String) throws(Error) -> DeviceIdentity {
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
    }
}

/// Where a Mac keeps its device key. The key is the device's identity: replacing it means every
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
    public let privateKey: SecKey
    public let protection: DeviceKeyProtection
    /// Why a Secure Enclave key was asked for and a software key made instead; nil otherwise.
    public let fallbackReason: String?

    public init(privateKey: SecKey, protection: DeviceKeyProtection, fallbackReason: String? = nil) {
        self.privateKey = privateKey
        self.protection = protection
        self.fallbackReason = fallbackReason
    }
}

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
