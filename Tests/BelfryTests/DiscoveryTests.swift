// DiscoveryTests.swift

#if os(macOS)
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import Testing

@Suite struct ServiceTXTTests {
    let keyHash = String(repeating: "ab", count: 32)

    @Test func roundTripsThroughRecordData() throws {
        let txt = BelfryServiceTXT(protocolRange: 1...3, keyHash: keyHash.uppercased())
        #expect(txt.keyHashPrefix == "abababababababab")
        #expect(txt.pairs == ["txtvers": "1", "pmin": "1", "pmax": "3", "kh": "abababababababab", "variant": "prod"])
        #expect(BelfryServiceTXT(recordData: txt.recordData) == txt)
        #expect(BelfryServiceTXT(info: ServerInfo(name: "m", serverVersion: "1", keyHash: keyHash)).protocolRange
            == BelfryProtocolVersion.supported)
    }

    @Test func encodesLengthPrefixedSortedEntries() {
        let data = DNSTXTRecord.encode(["b": "2", "a": "xy"])
        #expect([UInt8](data) == [4] + Array("a=xy".utf8) + [3] + Array("b=2".utf8))
    }

    @Test func decodesLeniently() {
        var data = Data([3]) + Data("K=1".utf8)
        data += Data([3]) + Data("k=2".utf8)
        data += Data([4]) + Data("flag".utf8)
        data += Data([0])
        data += Data([2]) + Data("=x".utf8)
        data += Data([9]) + Data("short".utf8)
        #expect(DNSTXTRecord.decode(data) == ["k": "1", "flag": ""])
        #expect(DNSTXTRecord.decode(Data()) == [:])
    }

    @Test func rejectsMalformedRecords() {
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1"]) == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "2", "pmax": "1", "kh": "ab"]) == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "x", "pmax": "1", "kh": "ab"]) == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "not-hex"]) == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": ""]) == nil)
        #expect(BelfryServiceTXT(recordData: Data([0xff])) == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "AB", "future": "x"])?.keyHashPrefix == "ab")
    }

    @Test func prefixIsOnlyAHint() {
        let txt = BelfryServiceTXT(keyHash: keyHash)
        #expect(txt.mayMatch(keyHash: keyHash))
        #expect(txt.mayMatch(keyHash: String(repeating: "ab", count: 8) + String(repeating: "00", count: 24)))
        #expect(!txt.mayMatch(keyHash: String(repeating: "cd", count: 32)))
        #expect(txt.isCompatible)
        #expect(!BelfryServiceTXT(protocolRange: 90...99, keyHash: keyHash).isCompatible)
    }
}

@Suite struct DiscoveredServerTests {
    @Test func baseURLBracketsIPv6() {
        let v4 = DiscoveredServer(name: "a", host: "100.64.0.2", port: 7621, source: .tailnet(login: nil), txt: nil)
        let v6 = DiscoveredServer(name: "a", host: "fd7a:115c::2", port: 7621, source: .tailnet(login: nil), txt: nil)
        let dns = DiscoveredServer(name: "a", host: "studio.local", port: 7621, source: .bonjour(name: "a", domain: "local."), txt: nil)
        #expect(v4.baseURL.absoluteString == "https://100.64.0.2:7621")
        #expect(v6.baseURL.absoluteString == "https://[fd7a:115c::2]:7621")
        #expect(dns.baseURL.absoluteString == "https://studio.local:7621")
    }

    @Test func possibleMatchesUsesThePrefixWhenThereIsOne() {
        let first = PairedDevice(pin: KeyPin(hex: String(repeating: "ab", count: 32)), name: "Studio", pairedAt: .now)
        let second = PairedDevice(pin: KeyPin(hex: String(repeating: "cd", count: 32)), name: "Air", pairedAt: .now)
        let advertised = DiscoveredServer(name: "Studio", host: "studio.local", port: 1,
                                          source: .bonjour(name: "Studio", domain: "local."),
                                          txt: BelfryServiceTXT(keyHash: first.pin.hex))
        #expect(advertised.possibleMatches(in: [first, second]) == [first])
        let tailnet = DiscoveredServer(name: "studio", host: "studio.example.ts.net", port: 1,
                                       source: .tailnet(login: "me@example.com"), txt: nil)
        #expect(tailnet.possibleMatches(in: [first, second]) == [first, second])
    }
}

@Suite struct TailnetStatusTests {
    static let fixture = Data("""
        {
          "Version": "1.90.0",
          "BackendState": "Running",
          "Self": {"HostName": "air", "DNSName": "air.example.ts.net.", "UserID": 1,
                   "TailscaleIPs": ["100.64.0.1", "fd7a:115c::1"], "OS": "macOS", "Online": true},
          "Peer": {
            "nodekey:a": {"HostName": "studio", "DNSName": "studio.example.ts.net.", "UserID": 1,
                          "TailscaleIPs": ["100.64.0.2", "fd7a:115c::2"], "OS": "macOS", "Online": true},
            "nodekey:b": {"HostName": "mini", "DNSName": "mini.example.ts.net.", "UserID": 1,
                          "TailscaleIPs": ["100.64.0.3"], "OS": "macOS", "Online": false},
            "nodekey:c": {"HostName": "friend", "DNSName": "friend.example.ts.net.", "UserID": 2,
                          "TailscaleIPs": ["100.64.0.4"], "OS": "macOS", "Online": true},
            "nodekey:d": {"HostName": "server", "DNSName": "server.example.ts.net.", "UserID": 3,
                          "TailscaleIPs": ["100.64.0.5"], "OS": "linux", "Online": true},
            "nodekey:e": {"HostName": "nodns", "DNSName": "", "UserID": 1,
                          "TailscaleIPs": ["fd7a:115c::6", "100.64.0.6"], "OS": "macOS", "Online": true},
            "nodekey:f": {"HostName": "noaddress", "DNSName": "", "UserID": 1, "TailscaleIPs": [], "Online": true}
          },
          "User": {
            "1": {"ID": 1, "LoginName": "me@example.com"},
            "2": {"ID": 2, "LoginName": "friend@example.com"},
            "3": {"ID": 3, "LoginName": "tagged-devices"}
          },
          "Unknown": {"ignored": true}
        }
        """.utf8)

    @Test func parsesSelfAndPeers() throws {
        let status = try TailnetStatus(json: Self.fixture)
        #expect(status.me.dnsName == "air.example.ts.net")
        #expect(status.me.login == "me@example.com")
        #expect(status.me.userID == 1)
        #expect(status.peers.count == 6)
        let studio = try #require(status.peers.first { $0.hostName == "studio" })
        #expect(studio.addresses == ["100.64.0.2", "fd7a:115c::2"])
        #expect(studio.login == "me@example.com")
        #expect(studio.online)
    }

    @Test func candidatesAreOnlineAndOwnedBySameUser() throws {
        let status = try TailnetStatus(json: Self.fixture)
        let candidates = status.candidates(port: 7621)
        #expect(candidates.map(\.host) == ["100.64.0.6", "studio.example.ts.net"])
        #expect(candidates.map(\.name) == ["nodns", "studio"])
        #expect(candidates.allSatisfy { $0.port == 7621 && $0.txt == nil })
        #expect(candidates.allSatisfy { $0.source == .tailnet(login: "me@example.com") })
        #expect(status.candidatePeers(onlineOnly: false).map(\.hostName).sorted() == ["mini", "nodns", "studio"])
        #expect(status.candidatePeers(sameUserOnly: false).map(\.hostName).sorted()
            == ["friend", "nodns", "server", "studio"])
    }

    @Test func noUserMeansNoSameUserPeers() throws {
        let json = Data("""
            {"BackendState": "Running", "Self": {"HostName": "air"},
             "Peer": {"k": {"HostName": "x", "DNSName": "x.ts.net.", "Online": true}}}
            """.utf8)
        let status = try TailnetStatus(json: json)
        #expect(status.candidatePeers().isEmpty)
        #expect(status.me.login == nil)
    }

    @Test func rejectsStoppedOrForeignInput() {
        #expect(throws: TailnetStatus.ParseError.notRunning(backendState: "NeedsLogin")) {
            try TailnetStatus(json: Data(#"{"BackendState": "NeedsLogin", "Self": {}}"#.utf8))
        }
        #expect(throws: TailnetStatus.ParseError.notTailscaleStatus) { try TailnetStatus(json: Data("nope".utf8)) }
        #expect(throws: TailnetStatus.ParseError.notTailscaleStatus) { try TailnetStatus(json: Data("{}".utf8)) }
    }
}

/// Advertises and browses through this Mac's mDNSResponder, on the local-only interface so
/// nothing reaches the network. Each test uses its own service name.
@Suite(.timeLimit(.minutes(1))) struct BonjourTests {
    @Test func browserFindsResolvesAndLosesAnAdvertisedServer() async throws {
        let name = "belfry-test-\(UUID().uuidString.prefix(8))"
        let keyHash = String(repeating: "5a", count: 32)
        let info = ServerInfo(name: "Test", serverVersion: "0", keyHash: keyHash)
        var events = BelfryBrowser.browse(scope: .localOnly).makeAsyncIterator()
        let advertiser = BelfryAdvertiser(info: info, port: 47_621, name: name, scope: .localOnly)
        let registration = try await advertiser.start()
        #expect(registration.name == name)

        var found: DiscoveredServer?
        while found == nil, let event = try await events.next() {
            if case .found(let server) = event, server.name == name { found = server }
        }
        let server = try #require(found)
        #expect(server.port == 47_621)
        #expect(!server.host.isEmpty && !server.host.hasSuffix("."))
        #expect(server.txt == BelfryServiceTXT(info: info))
        #expect(server.source == .bonjour(name: name, domain: registration.domain))

        advertiser.stop()
        var lost = false
        while !lost, let event = try await events.next() {
            if case .lost(let lostName, _) = event, lostName == name { lost = true }
        }
        #expect(lost)
    }

    @Test func startingTwiceFails() async throws {
        let info = ServerInfo(name: "Test", serverVersion: "0", keyHash: String(repeating: "00", count: 32))
        let advertiser = BelfryAdvertiser(info: info, port: 47_622, name: "belfry-test-\(UUID().uuidString.prefix(8))",
                                          scope: .localOnly)
        try await advertiser.start()
        await #expect(throws: BelfryAdvertiser.Error.alreadyStarted) { try await advertiser.start() }
        advertiser.stop()
    }
}
#endif
