// ClientStoreTests.swift

import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
import Foundation
import Testing

@Suite struct ClientStoreTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("client-store-\(UUID().uuidString)")
    let when = Date(timeIntervalSince1970: 1_800_000_000)

    func host(_ name: String, _ pin: String = "aa") -> PairedHost {
        PairedHost(name: name, url: URL(string: "https://\(name):7622")!, keyHash: pin, pairedAt: when)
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
}
