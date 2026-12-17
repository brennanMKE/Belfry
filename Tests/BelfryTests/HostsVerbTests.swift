// HostsVerbTests.swift

#if canImport(BelfryRemoteCLI)
import BelfryCLIKit
import BelfryIdentity
import BelfryRemoteCLI
import Foundation
import Testing

@Suite struct HostsVerbTests {
    @Test func removingTheDefaultSaysWhichHostIsTheDefaultNow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        try BelfryClientStore(folder: folder).updateHosts { hosts in
            hosts.upsert(PairedHost(name: "cameron", url: URL(string: "https://cameron:7622")!, keyHash: "aa", pairedAt: when))
            hosts.upsert(PairedHost(name: "yoyo", url: URL(string: "https://yoyo:7622")!, keyHash: "bb", pairedAt: when))
        }
        let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": folder.path], remote: RemoteRunner())

        let first = await BelfryCLI.run(["hosts", "remove", "cameron"], context: context)
        #expect(first.exitCode == .ok)
        #expect(first.stdout.hasPrefix("removed cameron; yoyo is now the default;"))
        let last = await BelfryCLI.run(["hosts", "remove", "yoyo"], context: context)
        #expect(last.stdout.hasPrefix("removed yoyo; no host is the default now;"))
    }

    @Test func removingAnotherHostLeavesTheDefaultUnmentioned() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        try BelfryClientStore(folder: folder).updateHosts { hosts in
            hosts.upsert(PairedHost(name: "cameron", url: URL(string: "https://cameron:7622")!, keyHash: "aa", pairedAt: when))
            hosts.upsert(PairedHost(name: "yoyo", url: URL(string: "https://yoyo:7622")!, keyHash: "bb", pairedAt: when))
        }
        let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": folder.path], remote: RemoteRunner())
        let result = await BelfryCLI.run(["hosts", "remove", "yoyo"], context: context)
        #expect(result.stdout.hasPrefix("removed yoyo; unpair this machine"))
    }

    /// A client-only Mac's first run says how to pair; `--json` stays an empty list.
    @Test func listingNoHostsSaysHowToPair() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": folder.path], remote: RemoteRunner())
        let result = await BelfryCLI.run(["hosts"], context: context)
        #expect(result.exitCode == .ok)
        #expect(result.stdout.hasPrefix("no hosts paired yet; run `belfry pair` on the host, then `belfry hosts pair <host>:<port>` here"))
        let json = await BelfryCLI.run(["hosts", "--json"], context: context)
        #expect(json.exitCode == .ok)
        #expect(!json.stdout.contains("no hosts paired"))
    }
}
#endif
