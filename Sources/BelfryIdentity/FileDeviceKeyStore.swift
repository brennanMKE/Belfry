// FileDeviceKeyStore.swift

import BelfryProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(os)
import os
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The device key in a file only the user can read (0600 in a 0700 folder), for hosts without
/// a keychain access group, such as a bare helper executable signed without entitlements.
///
/// With `.secureEnclave` the file holds a Secure Enclave key blob: the private key never leaves
/// the Secure Enclave, and the blob is useless on another Mac. With `.software` it holds the
/// private key itself, protected only by file permissions. An existing file is loaded as
/// whichever kind it holds, and never replaced: if it can't be loaded, `loadOrCreate` throws, as
/// it does when the file or its folder is open to other users (`permissionProblem`).
/// `DeviceKey.protection` says which kind was used.
///
/// The format is one kind byte then the payload: `0x01` + the X9.63 private key (97 bytes) for
/// a software key, `0x02` + CryptoKit's Secure Enclave key blob. Off Apple platforms there is no
/// Secure Enclave: only software keys are made or loaded.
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

    public func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey {
        if let data = try existingContents() {
            return try Self.key(from: data)
        }
        #if canImport(Security)
        let wantsEnclave: Bool
        switch protection {
        case .secureEnclave:
            guard SecureEnclave.isAvailable else { throw .secureEnclaveUnavailable }
            wantsEnclave = true
        case .software:
            wantsEnclave = false
        case .preferSecureEnclave:
            wantsEnclave = true
        }
        var fallbackReason: String?
        if wantsEnclave {
            do throws(DeviceIdentity.Error) {
                let data = try Self.makeEnclaveKeyFile()
                let key = try Self.key(from: data)
                try write(data)
                return key
            } catch {
                guard protection == .preferSecureEnclave else { throw error }
                fallbackReason = "\(error)"
                Self.logger.error("Secure Enclave device key unavailable, using a software key: \(String(describing: error), privacy: .public)")
            }
        }
        #else
        if protection == .secureEnclave { throw .secureEnclaveUnavailable }
        let fallbackReason: String? = nil
        #endif
        let data = Data([Kind.software.rawValue]) + P256.Signing.PrivateKey().x963Representation
        let key = try Self.key(from: data)
        try write(data)
        #if canImport(Security)
        return DeviceKey(privateKey: key.privateKey, protection: .software, fallbackReason: fallbackReason)
        #else
        return DeviceKey(signer: key.signer, protection: .software, fallbackReason: fallbackReason)
        #endif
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

    private static var logger: Logger { BelfryLogging.logger("DeviceKey") }

    /// The software key in a key file's bytes: what a `0x01` file holds on any platform.
    public static func softwareSigner(from data: Data) throws(DeviceIdentity.Error) -> SoftwareDeviceSigner {
        guard data.first == Kind.software.rawValue else { throw .file("not a software key file") }
        do { return try SoftwareDeviceSigner(x963Representation: Data(data.dropFirst())) }
        catch { throw .keyCreationFailed(error.reason) }
    }

    #if canImport(Security)
    private static func makeEnclaveKeyFile() throws(DeviceIdentity.Error) -> Data {
        guard SecureEnclave.isAvailable else { throw .secureEnclaveUnavailable }
        do {
            return Data([Kind.secureEnclave.rawValue]) + (try SecureEnclave.P256.Signing.PrivateKey()).dataRepresentation
        } catch {
            throw .keyCreationFailed("\(error)")
        }
    }
    #endif

    /// The file's bytes, or nil only when there is no file. Any other failure (no permission, a
    /// folder in its place) throws, so an existing key is never mistaken for a missing one.
    private func existingContents() throws(DeviceIdentity.Error) -> Data? {
        // O_NONBLOCK so a FIFO in the key's place is refused instead of hanging the open.
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw .file("can't read \(url.lastPathComponent): \(String(cString: strerror(code)))")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw .file("can't read \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        var folder = stat()
        let folderPath = url.deletingLastPathComponent().path
        guard stat(folderPath, &folder) == 0 else {
            throw .file("can't read \(folderPath): \(String(cString: strerror(errno)))")
        }
        if let problem = Self.permissionProblem(file: info, folder: folder, path: url.path, folderPath: folderPath, user: geteuid()) {
            throw .file(problem)
        }
        do {
            return try handle.readToEnd() ?? Data()
        } catch {
            throw .file("can't read \(url.lastPathComponent): \(error)")
        }
    }

    /// Why a key file can't be trusted, as OpenSSH judges a private key (issue 0124): it must be
    /// a regular file owned by this user with no group or other bits, in a folder others can't
    /// write to (a sticky folder such as /tmp is fine: others can't replace what's in it).
    static func permissionProblem(file: stat, folder: stat, path: String, folderPath: String, user: uid_t) -> String? {
        let mode = file.st_mode
        guard mode & S_IFMT == S_IFREG else { return "the device key \(path) isn't a regular file" }
        guard file.st_uid == user else {
            return "the device key \(path) belongs to user \(file.st_uid), not \(user): fix with chown \(user) '\(path)'"
        }
        let loose = mode & 0o077
        if loose != 0 {
            return "the device key \(path) has mode \(String(mode & 0o777, radix: 8)), so other users may read or change it: "
                + "fix with chmod 600 '\(path)'"
        }
        if folder.st_mode & 0o022 != 0, folder.st_mode & S_ISVTX == 0 {
            return "the device key's folder \(folderPath) has mode \(String(folder.st_mode & 0o777, radix: 8)), so other users may "
                + "replace the key: fix with chmod go-w '\(folderPath)'"
        }
        return nil
    }

    /// Creates the file with O_EXCL, so a file that appeared since the read is never overwritten.
    private func write(_ data: Data) throws(DeviceIdentity.Error) {
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw .file("\(error)")
        }
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw .file("can't create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw .file("can't write \(url.lastPathComponent): \(error)")
        }
    }

    #if canImport(Security)
    static func key(from data: Data) throws(DeviceIdentity.Error) -> DeviceKey {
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
        return DeviceKey(privateKey: key, protection: kind == .secureEnclave ? .secureEnclave : .software)
    }
    #else
    static func key(from data: Data) throws(DeviceIdentity.Error) -> DeviceKey {
        guard let first = data.first, let kind = Kind(rawValue: first) else { throw .file("unknown key file format") }
        switch kind {
        case .software:
            return DeviceKey(signer: try softwareSigner(from: data), protection: .software)
        case .secureEnclave:
            throw .file("the key file holds a Secure Enclave key, usable only on the Mac that made it")
        }
    }
    #endif
}
