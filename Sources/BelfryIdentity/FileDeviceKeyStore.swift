// FileDeviceKeyStore.swift

import CryptoKit
import Foundation
import Security

/// The device key in a file only the user can read (0600 in a 0700 folder), for hosts without
/// a keychain access group, such as a bare helper executable signed without entitlements.
///
/// With `.secureEnclave` the file holds a Secure Enclave key blob: the private key never leaves
/// the Secure Enclave, and the blob is useless on another Mac. With `.software` it holds the
/// private key itself, protected only by file permissions. An existing file is loaded as
/// whichever kind it holds.
public struct FileDeviceKeyStore: DeviceKeyStore {
    public enum Protection: Sendable {
        case secureEnclave
        case software
        /// The Secure Enclave when this Mac has one, software otherwise.
        case preferSecureEnclave
    }

    public var url: URL
    public var protection: Protection

    public init(url: URL, protection: Protection = .preferSecureEnclave) {
        self.url = url
        self.protection = protection
    }

    private enum Kind: UInt8 {
        case software = 1
        case secureEnclave = 2
    }

    public func loadOrCreate() throws(DeviceIdentity.Error) -> SecKey {
        if let data = FileManager.default.contents(atPath: url.path) {
            return try Self.key(from: data)
        }
        let data = try makeKeyFile()
        try write(data)
        return try Self.key(from: data)
    }

    public func delete() throws(DeviceIdentity.Error) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            throw .file("\(error)")
        }
    }

    private func makeKeyFile() throws(DeviceIdentity.Error) -> Data {
        let useSecureEnclave: Bool
        switch protection {
        case .secureEnclave:
            guard SecureEnclave.isAvailable else { throw .secureEnclaveUnavailable }
            useSecureEnclave = true
        case .software:
            useSecureEnclave = false
        case .preferSecureEnclave:
            useSecureEnclave = SecureEnclave.isAvailable
        }
        if useSecureEnclave {
            do {
                let key = try SecureEnclave.P256.Signing.PrivateKey()
                return Data([Kind.secureEnclave.rawValue]) + key.dataRepresentation
            } catch {
                throw .keyCreationFailed("\(error)")
            }
        }
        return Data([Kind.software.rawValue]) + P256.Signing.PrivateKey().x963Representation
    }

    private func write(_ data: Data) throws(DeviceIdentity.Error) {
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard FileManager.default.createFile(atPath: url.path, contents: data,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            throw .file("\(error)")
        }
    }

    static func key(from data: Data) throws(DeviceIdentity.Error) -> SecKey {
        guard let first = data.first, let kind = Kind(rawValue: first) else { throw .file("unknown key file format") }
        let payload = Data(data.dropFirst())
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        let keyData: Data
        switch kind {
        case .software:
            attributes[kSecAttrKeySizeInBits as String] = 256
            keyData = payload
        case .secureEnclave:
            // "toid" is kSecAttrTokenOID, which the SDK doesn't export: it turns a Secure
            // Enclave key blob (CryptoKit's dataRepresentation) into a token-backed SecKey
            // without a keychain item or an entitlement.
            attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
            attributes["toid"] = payload
            keyData = Data()
        }
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, &error) else {
            throw .keyCreationFailed(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        return key
    }
}
