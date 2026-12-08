// KeyStoreTests.swift

import BelfryIdentity
import BelfryProtocol
import CryptoKit
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct FileDeviceKeyStoreTests {
    static func temporaryKeyURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "belfry-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "device.key")
    }

    func roundTrip(_ protection: FileDeviceKeyStore.Protection) throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileDeviceKeyStore(url: url, protection: protection)

        let first = try DeviceIdentity(privateKey: store.loadOrCreate(), name: "mac")
        let second = try DeviceIdentity(privateKey: store.loadOrCreate(), name: "mac")
        #expect(first.pin == second.pin)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        #expect((folder[.posixPermissions] as? Int) == 0o700)

        try store.delete()
        let replaced = try DeviceIdentity(privateKey: store.loadOrCreate(), name: "mac")
        #expect(replaced.pin != first.pin)
    }

    @Test func softwareKeyPersists() throws {
        try roundTrip(.software)
    }

    @Test(.enabled(if: SecureEnclave.isAvailable)) func secureEnclaveKeyPersists() throws {
        try roundTrip(.secureEnclave)
    }

    @Test(.enabled(if: SecureEnclave.isAvailable)) func secureEnclaveIdentityServesMutualTLS() async throws {
        let url = Self.temporaryKeyURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clientKey = try FileDeviceKeyStore(url: url, protection: .secureEnclave).loadOrCreate()
        let clientIdentity = try DeviceIdentity(privateKey: clientKey, name: "enclave client")
        let serverURL = url.deletingLastPathComponent().appending(path: "server.key")
        let serverKey = try FileDeviceKeyStore(url: serverURL, protection: .secureEnclave).loadOrCreate()
        let serverIdentity = try DeviceIdentity(privateKey: serverKey, name: "enclave server")
        try await LoopbackServer.with(pairedClients: [clientIdentity], serverIdentity: serverIdentity) { server in
            let info = try await server.client(clientIdentity).info()
            #expect(info.keyHash == server.serverIdentity.pin.hex)
        }
    }
}
