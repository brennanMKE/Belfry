// InMemoryDeviceKeyStore.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A software P-256 device key made when the store is made and kept only in this process's
/// memory: never written to a file, the Keychain or the Secure Enclave. For a throwaway server
/// (`belfry-host test-server`, issue 0215), whose key must not outlive it.
public struct InMemoryDeviceKeyStore: DeviceKeyStore {
    private let x963: Data

    public init() {
        x963 = P256.Signing.PrivateKey().x963Representation
    }

    public func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey {
        // A software key file's bytes (kind 0x01), turned into a key without touching a file.
        try FileDeviceKeyStore.key(from: Data([1]) + x963)
    }

    public func delete() throws(DeviceIdentity.Error) {}
}
