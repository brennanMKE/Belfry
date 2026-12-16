// ClientStoreTests.swift

import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
import Foundation
import Testing

@Suite struct ClientStoreTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("client-store-\(UUID().uuidString)")
    let when = Date(timeIntervalSince1970: 1_800_000_000)

    func host(_ name: String, _ pin: String? = nil) -> PairedHost {
        let pin = pin ?? String(name.utf8.map { String(format: "%02x", $0) }.joined())
        return PairedHost(name: name, url: URL(string: "https://\(name):7622")!, keyHash: pin, pairedAt: when)
    }

    @Test func concurrentWritersLoseNothing() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("shared")
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            // A store per writer, as each app has its own.
            try? BelfryClientStore(folder: folder).updateHosts { $0.upsert(host("h\(index)")) }
        }
        #expect(try BelfryClientStore(folder: folder).hosts().hosts.count == 24)
    }

    @Test func oneKeyIsMadeAndSharedByEveryClient() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("shared")
        let first = try BelfryClientStore(folder: folder).identity(name: "Mac", protection: .software)
        let second = try BelfryClientStore(folder: folder).identity(name: "Mac", protection: .software)
        #expect(first.pin == second.pin)
    }

    @Test func adoptsAnOlderFolderOnlyWhenItHasNoKeyYet() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = BelfryClientStore(folder: root.appendingPathComponent("co.sstools.Belfry.cli"))
        let legacyPin = try legacy.identity(name: "old", protection: .software).pin
        try legacy.updateHosts { $0.upsert(host("yoyo")); $0.upsert(host("cameron", "bb")); $0.defaultHost = "cameron" }

        let shared = BelfryClientStore(folder: root.appendingPathComponent("shared"))
        #expect(try shared.adopt(keyFile: legacy.keyURL, hosts: try legacy.hosts()))
        #expect(try shared.identity(name: "Mac").pin == legacyPin)
        #expect(try shared.hosts() == PairedHosts(hosts: [host("cameron", "bb"), host("yoyo")], defaultHost: "cameron"))
        let mode = try FileManager.default.attributesOfItem(atPath: shared.keyURL.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        let other = BelfryClientStore(folder: root.appendingPathComponent("other"))
        _ = try other.identity(name: "x", protection: .software)
        #expect(try shared.adopt(keyFile: other.keyURL, hosts: PairedHosts(hosts: [host("diane")])) == false)
        #expect(try shared.identity(name: "Mac").pin == legacyPin)
        #expect(try shared.hosts().host(named: "diane") == nil)
    }

    @Test func aHostIsItsKeyAndItsNameOnlyALabel() {
        var hosts = PairedHosts()
        hosts.upsert(host("mac", "aa"))
        #expect(hosts.upsert(host("mac", "bb")).name == "mac-2")
        #expect(hosts.upsert(host("mac", "cc")).name == "mac-3")
        #expect(hosts.hosts.count == 3)
        // Pairing the same server again replaces it, even under a new name, and keeps it the default.
        hosts.upsert(PairedHost(name: "studio", url: URL(string: "https://studio:7622")!, keyHash: "aa", pairedAt: when))
        #expect(hosts.hosts.map(\.name) == ["mac-2", "mac-3", "studio"])
        #expect(hosts.defaultHost == "studio")
    }

    @Test func adoptReplacesAKeyThatNeverPaired() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = BelfryClientStore(folder: root.appendingPathComponent("shared"))
        _ = try shared.identity(name: "Mac", protection: .software)
        let batty = BelfryClientStore(folder: root.appendingPathComponent("batty"))
        let battyPin = try batty.identity(name: "Mac", protection: .software).pin
        #expect(try shared.adopt(keyFile: batty.keyURL, hosts: PairedHosts(hosts: [host("cameron")])))
        #expect(try shared.identity(name: "Mac").pin == battyPin)
        #expect(try shared.hosts().host(named: "cameron") != nil)
    }

    @Test func adoptTakesNothingOnceTheStoreHasPaired() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = BelfryClientStore(folder: root.appendingPathComponent("shared"))
        _ = try shared.identity(name: "Mac", protection: .software)
        try shared.updateHosts { $0.upsert(host("cameron")) }
        try shared.updateHosts { $0.remove("cameron") }
        let batty = BelfryClientStore(folder: root.appendingPathComponent("batty"))
        _ = try batty.identity(name: "Mac", protection: .software)
        #expect(try shared.adopt(keyFile: batty.keyURL, hosts: PairedHosts(hosts: [host("cameron")])) == false)
        #expect(try shared.hosts().hosts.isEmpty)
    }

    @Test func removingTheDefaultPicksAnother() {
        var hosts = PairedHosts()
        hosts.upsert(host("yoyo"))
        hosts.upsert(host("cameron"))
        #expect(hosts.preferred?.name == "yoyo")
        hosts.remove("yoyo")
        #expect(hosts.defaultHost == "cameron")
        hosts.remove("cameron")
        #expect(hosts.preferred == nil)
    }

    @Test func eachVariantHasItsOwnStore() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let prod = BelfryClientStore.standard(variant: .prod, environment: [:], applicationSupport: root)
        let beta = BelfryClientStore.standard(variant: .beta, environment: [:], applicationSupport: root)
        #expect(prod.folder.lastPathComponent == "co.sstools.Belfry.client")
        #expect(beta.folder.lastPathComponent == "co.sstools.Belfry.beta.client")
        try beta.updateHosts { $0.upsert(host("cameron")) }
        _ = try beta.identity(name: "Mac", protection: .software)
        #expect(try prod.hosts().hosts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: prod.keyURL.path))
        try prod.updateHosts { $0.upsert(host("yoyo")) }
        #expect(try beta.hosts().hosts.map(\.name) == ["cameron"])
        // A marked regular store is never taken for the old shared one.
        let again = BelfryClientStore.standard(variant: .beta, environment: [:], applicationSupport: root)
        #expect(try again.hosts().hosts.map(\.name) == ["cameron"])
        #expect(try BelfryClientStore.standard(variant: .prod, environment: [:], applicationSupport: root).hosts().hosts.map(\.name) == ["yoyo"])
    }

    @Test func theOldPerMacStoreBecomesBetas() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = BelfryClientStore(folder: root.appendingPathComponent("co.sstools.Belfry.client"))
        try old.updateHosts { $0.upsert(host("cameron")) }
        let key = try old.identity(name: "Mac", protection: .software)

        let prod = BelfryClientStore.standard(variant: .prod, environment: [:], applicationSupport: root)
        #expect(try prod.hosts().hosts.isEmpty)
        let beta = BelfryClientStore.standard(variant: .beta, environment: [:], applicationSupport: root)
        #expect(try beta.hosts().hosts.map(\.name) == ["cameron"])
        #expect(try beta.identity(name: "Mac", protection: .software).pin == key.pin)
        try prod.updateHosts { $0.upsert(host("yoyo")) }
        #expect(try BelfryClientStore.standard(variant: .beta, environment: [:], applicationSupport: root).hosts().hosts.map(\.name) == ["cameron"])
    }

    @Test func theOldPerMacStoreIsMovedAsideWhenBetaHasItsOwn() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let beta = BelfryClientStore.standard(variant: .beta, environment: [:], applicationSupport: root)
        try beta.updateHosts { $0.upsert(host("yoyo")) }
        let old = BelfryClientStore(folder: root.appendingPathComponent("co.sstools.Belfry.client"))
        try old.updateHosts { $0.upsert(host("cameron")) }

        let prod = BelfryClientStore.standard(variant: .prod, environment: [:], applicationSupport: root)
        #expect(try prod.hosts().hosts.isEmpty)
        #expect(try beta.hosts().hosts.map(\.name) == ["yoyo"])
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(names.contains { $0.hasPrefix("co.sstools.Belfry.client.per-mac-") })
    }
}
