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

    /// The key a test server's previous image carried across a hand-off (issue 0238).
    package init(handoffKey: Data) throws(DeviceIdentity.Error) {
        _ = try FileDeviceKeyStore.key(from: Data([1]) + handoffKey)
        x963 = handoffKey
    }

    /// The key's bytes, for a test server's hand-off state (issue 0238) and the record in its home
    /// that `--restart` reads (issue 0255): only this store, whose key never outlives the test
    /// server's home, has them to give. No other store offers its key.
    package var handoffKey: Data { x963 }

    public func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey {
        // A software key file's bytes (kind 0x01), turned into a key without touching a file.
        try FileDeviceKeyStore.key(from: Data([1]) + x963)
    }

    public func delete() throws(DeviceIdentity.Error) {}
}
