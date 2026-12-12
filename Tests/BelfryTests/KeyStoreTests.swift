// KeyStoreTests.swift

import BelfryIdentity
import BelfryProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct FileDeviceKeyStoreTests {
    static func temporaryKeyURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "belfry-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "device.key")
    }

    func roundTrip(_ protection: FileDeviceKeyStore.Protection, expecting expected: DeviceKeyProtection) throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileDeviceKeyStore(url: url, protection: protection)

        let firstKey = try store.loadOrCreate()
        #expect(firstKey.protection == expected)
        #expect(firstKey.fallbackReason == nil)
        let first = try DeviceIdentity(key: firstKey, name: "mac")
        let secondKey = try store.loadOrCreate()
        #expect(secondKey.protection == expected)
        let second = try DeviceIdentity(key: secondKey, name: "mac")
        #expect(first.pin == second.pin)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        #expect((folder[.posixPermissions] as? Int) == 0o700)

        try store.delete()
        let replaced = try DeviceIdentity(key: store.loadOrCreate(), name: "mac")
        #expect(replaced.pin != first.pin)
    }

    @Test func softwareKeyPersists() throws {
        try roundTrip(.software, expecting: .software)
    }

    #if canImport(Security)
    @Test(.enabled(if: SecureEnclave.isAvailable)) func secureEnclaveKeyPersists() throws {
        try roundTrip(.secureEnclave, expecting: .secureEnclave)
        try roundTrip(.preferSecureEnclave, expecting: .secureEnclave)
    }
    #else
    @Test func noSecureEnclaveOffApplePlatforms() throws {
        try roundTrip(.preferSecureEnclave, expecting: .software)
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(throws: DeviceIdentity.Error.self) { try FileDeviceKeyStore(url: url, protection: .secureEnclave).loadOrCreate() }
    }
    #endif

    @Test func unreadableKeyFileIsNeverReplaced() throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x7F, 1, 2, 3]).write(to: url)
        #expect(throws: DeviceIdentity.Error.self) { try FileDeviceKeyStore(url: url).loadOrCreate() }
        #expect(FileManager.default.contents(atPath: url.path) == Data([0x7F, 1, 2, 3]))
    }

    @Test func keyFileWithoutReadPermissionIsNeverReplaced() throws {
        let url = Self.temporaryKeyURL()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        let store = FileDeviceKeyStore(url: url, protection: .software)
        _ = try store.loadOrCreate()
        let original = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        #expect(throws: DeviceIdentity.Error.self) { try store.loadOrCreate() }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func emptyKeyFileIsNeverReplaced() throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        #expect(throws: DeviceIdentity.Error.self) { try FileDeviceKeyStore(url: url, protection: .software).loadOrCreate() }
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test func aFolderInPlaceOfTheKeyFileThrows() throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(throws: DeviceIdentity.Error.self) { try FileDeviceKeyStore(url: url, protection: .software).loadOrCreate() }
    }

    #if os(macOS)
    @Test(.enabled(if: SecureEnclave.isAvailable)) func secureEnclaveIdentityServesMutualTLS() async throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clientKey = try FileDeviceKeyStore(url: url, protection: .secureEnclave).loadOrCreate().privateKey
        let clientIdentity = try DeviceIdentity(privateKey: clientKey, name: "enclave client")
        let serverURL = url.deletingLastPathComponent().appending(path: "server.key")
        let serverKey = try FileDeviceKeyStore(url: serverURL, protection: .secureEnclave).loadOrCreate().privateKey
        let serverIdentity = try DeviceIdentity(privateKey: serverKey, name: "enclave server")
        try await LoopbackServer.with(pairedClients: [clientIdentity], serverIdentity: serverIdentity) { server in
            let info = try await server.client(clientIdentity).info()
            #expect(info.keyHash == server.serverIdentity.pin.hex)
        }
    }
    #endif
}
