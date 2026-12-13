// DeviceAddressesTests.swift

@testable import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
import Foundation
import Synchronization
import Testing

/// Issue 0107: `belfry pair` says exactly which address to enter on the other device.
@Suite(.timeLimit(.minutes(1))) struct DeviceAddressesTests {
    static let yoyoStatus = Data("""
        {"BackendState":"Running","Self":{"HostName":"yoyo","DNSName":"yoyo.sawfish-byzantine.ts.net.",
         "TailscaleIPs":["fd7a:115c:a1e0::1234:5678","100.101.102.103"],"UserID":1}}
        """.utf8)

    static var yoyoTailnet: TailnetStatus { get throws { try TailnetStatus(json: yoyoStatus) } }

    /// A Linux host with Docker, a bridge, Tailscale and two real interfaces.
    static let linuxInterfaces = [
        InterfaceAddress(interface: "lo", address: "127.0.0.1"),
        InterfaceAddress(interface: "lo", address: "::1"),
        InterfaceAddress(interface: "eth0", address: "192.168.4.50"),
        InterfaceAddress(interface: "eth0", address: "fe80::dea6:32ff:fe01:0203"),
        InterfaceAddress(interface: "eth0", address: "2604:5500::50"),
        InterfaceAddress(interface: "wlan0", address: "10.0.0.7"),
        InterfaceAddress(interface: "docker0", address: "172.17.0.1"),
        InterfaceAddress(interface: "br-3f2a", address: "172.18.0.1"),
        InterfaceAddress(interface: "veth12ab", address: "fe80::1"),
        InterfaceAddress(interface: "virbr0", address: "192.168.122.1"),
        InterfaceAddress(interface: "tailscale0", address: "100.101.102.103"),
        InterfaceAddress(interface: "tailscale0", address: "fd7a:115c:a1e0::1234:5678"),
        InterfaceAddress(interface: "eth1", address: "169.254.10.20"),
        // A CGNAT address on a real interface is still the tailnet's range.
        InterfaceAddress(interface: "eth2", address: "100.64.0.9"),
    ]

    /// A Mac: en0 with IPv4 and temporary IPv6 addresses, utun and awdl.
    static let macInterfaces = [
        InterfaceAddress(interface: "lo0", address: "127.0.0.1"),
        InterfaceAddress(interface: "en0", address: "192.168.4.42"),
        InterfaceAddress(interface: "en0", address: "2604:5500:c158:7f00::1"),
        InterfaceAddress(interface: "en0", address: "fe80::1c2b:3d4e"),
        InterfaceAddress(interface: "utun4", address: "100.103.26.102"),
        InterfaceAddress(interface: "awdl0", address: "fe80::aa"),
        InterfaceAddress(interface: "bridge100", address: "192.168.64.1"),
    ]

    @Test func tailnetNameFirstThenTailnetIPsThenTheLAN() throws {
        let addresses = DeviceAddresses.make(port: 7632, tailnet: try Self.yoyoTailnet, interfaces: Self.linuxInterfaces,
                                             bonjourName: nil)
        #expect(addresses.addresses.map(\.address) == [
            "yoyo.sawfish-byzantine.ts.net:7632", "100.101.102.103:7632", "[fd7a:115c:a1e0::1234:5678]:7632",
            "192.168.4.50:7632", "10.0.0.7:7632",
        ])
        #expect(addresses.addresses.map(\.kind) == [.tailnetName, .tailnetIPv4, .tailnetIPv6, .lanIPv4, .lanIPv4])
        #expect(addresses.addresses.map(\.recommended) == [true, false, false, false, false])
        #expect(addresses.recommended == "yoyo.sawfish-byzantine.ts.net:7632")
        #expect(addresses.tailscale && addresses.tailscaleNote == nil)
        #expect(addresses.lines() == [
            "  yoyo.sawfish-byzantine.ts.net:7632  (recommended: tailnet name)",
            "  100.101.102.103:7632                (tailnet IPv4)",
            "  [fd7a:115c:a1e0::1234:5678]:7632    (tailnet IPv6)",
            "  192.168.4.50:7632                   (LAN IPv4)",
            "  10.0.0.7:7632                       (LAN IPv4)",
        ])
    }

    @Test func aMacAddsItsBonjourNameBeforeTheLAN() throws {
        let tailnet = TailnetStatus(me: .init(hostName: "mini", dnsName: "mini.tail.ts.net", addresses: ["100.103.26.102"],
                                              userID: 1, login: nil, online: true), peers: [])
        let addresses = DeviceAddresses.make(port: 7622, tailnet: tailnet, interfaces: Self.macInterfaces, bonjourName: "mini")
        #expect(addresses.addresses.map(\.address) == ["mini.tail.ts.net:7622", "100.103.26.102:7622", "mini.local:7622",
                                                       "192.168.4.42:7622"])
        #expect(addresses.addresses[2].kind == .bonjour)
    }

    @Test func lanIPv6OnlyWithoutIPv4AndBracketed() {
        let interfaces = [InterfaceAddress(interface: "eth0", address: "2604:5500::50"),
                          InterfaceAddress(interface: "eth0", address: "fd00::5"),
                          InterfaceAddress(interface: "eth0", address: "fe80::5")]
        let addresses = DeviceAddresses.make(port: 7632, tailnet: nil, interfaces: interfaces, bonjourName: nil)
        #expect(addresses.addresses.map(\.address) == ["[2604:5500::50]:7632", "[fd00::5]:7632"])
        #expect(addresses.addresses.allSatisfy { $0.kind == .lanIPv6 })
    }

    @Test func withoutTailscaleTheLANComesFirstAndSaysWhy() {
        let addresses = DeviceAddresses.make(port: 7632, tailnet: nil, tailscaleNote: "Tailscale isn't running (Stopped)",
                                             interfaces: Self.linuxInterfaces, bonjourName: nil)
        #expect(addresses.recommended == "192.168.4.50:7632")
        #expect(!addresses.tailscale && addresses.tailscaleNote == "Tailscale isn't running (Stopped)")
        #expect(DeviceAddresses.make(port: 1, tailnet: nil, interfaces: [], bonjourName: nil).tailscaleNote
                == "Tailscale isn't available")
    }

    @Test func tailscaleStatusIsReadOrExplained() throws {
        #expect(DeviceAddresses.tailnet(fromStatusJSON: Self.yoyoStatus).0?.me.dnsName == "yoyo.sawfish-byzantine.ts.net")
        #expect(DeviceAddresses.tailnet(fromStatusJSON: nil).1?.hasPrefix("Tailscale isn't available") == true)
        let stopped = Data(#"{"BackendState":"Stopped","Self":{"DNSName":"yoyo.x.ts.net."}}"#.utf8)
        #expect(DeviceAddresses.tailnet(fromStatusJSON: stopped).1 == "Tailscale isn't running (Stopped)")
        #expect(DeviceAddresses.tailnet(fromStatusJSON: Data("nope".utf8)).1 == "Tailscale's status couldn't be read")
    }

    @Test func thePairHeaderNamesTheAddressTheNextStepAndThePIN() throws {
        let addresses = DeviceAddresses.make(port: 7632, tailnet: try Self.yoyoTailnet, interfaces: Self.linuxInterfaces,
                                             bonjourName: nil)
        let header = DeviceAddresses.pairingHeader(addresses, until: "9:54 PM", urlsCommand: "belfry urls --instance beta")
        #expect(header == """
            Pairing is open until 9:54 PM.

            Add this server on the other device at:
              yoyo.sawfish-byzantine.ts.net:7632  (recommended: tailnet name)
              100.101.102.103:7632                (tailnet IPv4)
              [fd7a:115c:a1e0::1234:5678]:7632    (tailnet IPv6)
              192.168.4.50:7632                   (LAN IPv4)
              10.0.0.7:7632                       (LAN IPv4)

            In Batty: Settings › Remote Terminals › Add Server…, enter yoyo.sawfish-byzantine.ts.net:7632
            A 4-digit PIN will appear here when the device connects.

            Waiting for a device. This ends by itself when the device pairs or the window closes. \
            Ctrl-C closes the pairing window only; the server keeps running.


            """)
    }

    @Test func thePairHeaderWithoutTailscaleWithoutAddressesOrWithTheAPIOff() {
        let lan = DeviceAddresses.make(port: 7632, tailnet: nil, interfaces: Self.linuxInterfaces, bonjourName: nil)
        let header = DeviceAddresses.pairingHeader(lan, until: "9:54 PM", urlsCommand: "belfry urls")
        #expect(header.contains("Tailscale isn't available, so only this network's addresses are listed.\n"))
        #expect(header.contains("enter 192.168.4.50:7632\n"))

        let none = DeviceAddresses.make(port: 7632, tailnet: nil, interfaces: [], bonjourName: nil)
        let empty = DeviceAddresses.pairingHeader(none, until: "9:54 PM", urlsCommand: "belfry urls --instance beta")
        #expect(empty.contains("No address found for the device API (port 7632); `belfry urls --instance beta` lists them."))
        #expect(empty.contains("A 4-digit PIN will appear here"))

        let off = DeviceAddresses.pairingHeader(nil, until: "9:54 PM", urlsCommand: "belfry urls")
        #expect(off.contains("device API is off") && !off.contains("PIN will appear"))
        #expect([header, empty, off].allSatisfy { $0.contains(DeviceAddresses.waitingLine) })
    }

    @Test func windowLengths() {
        #expect(DeviceAddresses.windowLength(seconds: 120) == "2 minutes")
        #expect(DeviceAddresses.windowLength(seconds: 60) == "1 minute")
        #expect(DeviceAddresses.windowLength(seconds: 90) == "90 seconds")
        #expect(DeviceAddresses.windowLength(seconds: 600) == "10 minutes")
        #expect(DeviceAddresses.windowAdjective(seconds: 120) == "2-minute")
        #expect(DeviceAddresses.windowAdjective(seconds: 45) == "45-second")
    }

    @Test func theRealInterfacesReadWithoutFailing() {
        // Whatever this machine has; every address is numeric and named.
        for entry in NetworkInterfaces.current() {
            #expect(!entry.interface.isEmpty && !entry.address.isEmpty && !entry.address.contains("%"))
        }
    }

    // MARK: - belfry pair

    @Test func pairOnLinuxSaysTheServerRunsWhereToAddItAndHowItEnds() async throws {
        let run = try await PairRun.run(["--instance", "beta", "pair"], apiPort: 7632, linux: true, unitPID: 42)
        #expect(run.output.exitCode == .ok)
        let text = run.written
        #expect(text.hasPrefix("Belfry beta is running on yoyo (systemd unit belfry-host@beta, up 4h 21m). "
            + "This opens a 2-minute pairing window on it; the server keeps running whatever happens here.\n\n"))
        #expect(text.contains("Pairing is open until "))
        #expect(text.contains("  yoyo.sawfish-byzantine.ts.net:7632  (recommended: tailnet name)\n"))
        #expect(text.contains("In Batty: Settings › Remote Terminals › Add Server…, enter yoyo.sawfish-byzantine.ts.net:7632\n"))
        #expect(text.contains("A 4-digit PIN will appear here when the device connects.\n"))
        #expect(text.contains(DeviceAddresses.waitingLine))
        #expect(!text.contains(".local:"))
        #expect(text.hasSuffix("Pairing window closed (2 minutes passed); the server keeps running. Run this again to pair.\n"))
    }

    @Test func pairOnAMacNamesTheLaunchAgentAndTheBonjourName() async throws {
        let run = try await PairRun.run(["pair", "--for", "60"], apiPort: 7622, linux: false, unitPID: 42)
        #expect(run.written.hasPrefix("Belfry prod is running on yoyo (LaunchAgent \(BelfryInstance.launchAgentLabel("prod")), up 4h 21m). "
            + "This opens a 1-minute pairing window on it;"))
        #expect(run.written.contains("  yoyo.local:7622 "))
        #expect(run.written.hasSuffix("Pairing window closed (1 minute passed); the server keeps running. Run this again to pair.\n"))
    }

    @Test func pairNamesThePIDWhenNoServiceRunsIt() async throws {
        let run = try await PairRun.run(["pair"], apiPort: 7632, linux: true, unitPID: nil)
        #expect(run.written.hasPrefix("Belfry prod is running on yoyo (pid 42, up 4h 21m). "))
    }

    @Test func pairRefusesWhenTheServerIsntRunningAndOpensNothing() async throws {
        let linux = try await PairRun.run(["--instance", "beta", "pair"], apiPort: 7632, linux: true, statusFails: true)
        #expect(linux.output.exitCode == .failed)
        #expect(linux.output.stderr == "belfry: Belfry beta isn't running on yoyo, so nothing can pair with it; this command "
            + "doesn't start it. Start it with: systemctl --user start belfry-host@beta\n")
        #expect(linux.opened == 0 && linux.written.isEmpty)
        let mac = try await PairRun.run(["--instance", "beta", "pair"], apiPort: 7632, linux: false, statusFails: true)
        #expect(mac.output.stderr.hasSuffix("Start it with: belfry --instance beta server start\n") && mac.opened == 0)
    }

    @Test func pairEndingsAreExplicit() async throws {
        let paired = try await PairRun.run(["pair"], apiPort: 7632, linux: true, pairs: "Batty on book")
        #expect(paired.written.hasSuffix("Paired \"Batty on book\". Pairing is closed; the server keeps running.\n"))
        #expect(paired.written.contains("Type this PIN on it:"))

        let elsewhere = try await PairRun.run(["pair"], apiPort: 7632, linux: true, expired: false)
        #expect(elsewhere.written.hasSuffix("\nPairing window closed; the server keeps running. Run this again to pair.\n"))

        let interrupted = try await PairRun.run(["pair"], apiPort: 7632, linux: true, interrupt: true)
        #expect(interrupted.output.exitCode == .ok)
        #expect(interrupted.closed == 1)
        #expect(interrupted.written.hasSuffix("\n\nPairing window closed; the server keeps running.\n"))
        #expect(Command.describeEnding(.interrupted, windowSeconds: 120) == "\nPairing window closed; the server keeps running.\n")
    }

    @Test func pairWithTheAPIOffSaysSoAndStillOpens() async throws {
        let run = try await PairRun.run(["pair"], apiPort: nil, linux: true)
        #expect(run.output.exitCode == .ok)
        #expect(run.written.contains("device API is off"))
        #expect(run.opened == 1)
    }

    @Test func pairWithoutTailscaleListsTheLAN() async throws {
        let run = try await PairRun.run(["--instance", "beta", "pair"], apiPort: 7632, linux: true, tailscale: TailscaleSnapshot())
        #expect(run.output.exitCode == .ok)
        #expect(run.written.contains("Tailscale isn't available"))
        #expect(run.written.contains("enter 192.168.4.50:7632\n"))
    }

    @Test func pairOpenJSONCarriesTheAddresses() async throws {
        let run = try await PairRun.run(["pair", "open", "--json"], apiPort: 7632, linux: true)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(run.output.stdout.utf8)) as? [String: Any])
        #expect(object["open"] as? Bool == true)
        let addresses = try #require(object["addresses"] as? [String: Any])
        #expect(addresses["port"] as? Int == 7632 && addresses["tailscale"] as? Bool == true)
        let list = try #require(addresses["addresses"] as? [[String: Any]])
        #expect(list.first?["address"] as? String == "yoyo.sawfish-byzantine.ts.net:7632")
        #expect(list.first?["recommended"] as? Bool == true && list.first?["kind"] as? String == "tailnetName")

        let text = try await PairRun.run(["pair", "open"], apiPort: 7632, linux: true)
        #expect(text.output.stdout.contains("enter yoyo.sawfish-byzantine.ts.net:7632\n"))
    }

    // MARK: - belfry-host --pair

    @Test func hostPairShowsThePINOnlyWithStdinAndStdoutTerminals() {
        #expect(BelfryHostMain.showsPIN(pair: true, stdinIsTerminal: true, stdoutIsTerminal: true))
        #expect(!BelfryHostMain.showsPIN(pair: true, stdinIsTerminal: true, stdoutIsTerminal: false))
        #expect(!BelfryHostMain.showsPIN(pair: true, stdinIsTerminal: false, stdoutIsTerminal: true))
        #expect(!BelfryHostMain.showsPIN(pair: false, stdinIsTerminal: true, stdoutIsTerminal: true))
    }

    @Test func hostPairLinesSayWhereThePINShows() throws {
        let addresses = DeviceAddresses.make(port: 7632, tailnet: try Self.yoyoTailnet, interfaces: Self.linuxInterfaces,
                                             bonjourName: nil)
        let here = BelfryHostMain.pairingLines(addresses, showsPIN: true, cli: "belfry --instance beta",
                                               urlsCommand: "belfry urls --instance beta")
        #expect(here.first == "pairing: add this server on the other device at:")
        #expect(here.contains("pairing: in Batty: Settings › Remote Terminals › Add Server…, enter yoyo.sawfish-byzantine.ts.net:7632"))
        #expect(here.contains("pairing: a 4-digit PIN will appear here when the device connects"))
        #expect(here.last == "pairing: this terminal runs the server itself: Ctrl-C here stops the server and ends its shells, "
            + "not just pairing (`belfry --instance beta pair` in another terminal pairs without that)")
        let logged = BelfryHostMain.pairingLines(DeviceAddresses.make(port: 7632, tailnet: nil, interfaces: [], bonjourName: nil),
                                                 showsPIN: false, cli: "belfry --instance beta",
                                                 urlsCommand: "belfry urls --instance beta")
        #expect(logged == [
            "pairing: Tailscale isn't available, so only this network's addresses are listed",
            "pairing: no address found for port 7632; `belfry urls --instance beta` lists them",
            "pairing: a 4-digit PIN will appear in `belfry --instance beta pair`, run in a terminal on this machine",
        ])
    }
}

/// A server's pairing window for `pair`'s output: it closes at once, after a device pairs by PIN
/// (`pairs`), or only when `closePairing` is called (`waitsForClose`).
final class PairingSocket: LocalTierClient, @unchecked Sendable {
    static let expiresAt = Date(timeIntervalSince1970: 1_000_000)
    static let keyHash = String(repeating: "ab", count: 32)

    let report: BelfryStatusReport?
    let pairs: String?
    let waitsForClose: Bool
    let opened = Mutex(0)
    let closed = Mutex(0)
    let polls = Mutex(0)
    let (closes, closeSignal) = AsyncStream<Void>.makeStream()

    init(report: BelfryStatusReport?, pairs: String?, waitsForClose: Bool) {
        self.report = report
        self.pairs = pairs
        self.waitsForClose = waitsForClose
    }

    func serverStatus() async throws -> BelfryStatusReport {
        guard let report else { throw LocalTierError.unavailable("no socket") }
        return report
    }

    func openPairing(seconds: Int?) async throws -> LocalPairingState {
        opened.withLock { $0 += 1 }
        return LocalPairingState(open: true, expiresAt: Self.expiresAt)
    }

    func closePairing() async throws {
        closed.withLock { $0 += 1 }
        closeSignal.yield()
        closeSignal.finish()
    }

    func pairingState(waitingUnlessChangedFrom known: [String]?) async throws -> LocalPairingState {
        let poll = polls.withLock { $0 += 1; return $0 }
        if let pairs {
            // Poll 1 shows the PIN; the long wait after it ends with the device paired.
            let pin = LocalPINPairing(id: "p", deviceName: pairs, keyHash: Self.keyHash, pin: "0429", triesLeft: 3, pinsLeft: 2)
            return poll == 1 ? LocalPairingState(open: true, expiresAt: Self.expiresAt, pin: pin) : LocalPairingState(open: false)
        }
        if waitsForClose {
            if known == nil, closed.withLock({ $0 }) == 0 { return LocalPairingState(open: true, expiresAt: Self.expiresAt) }
            for await _ in closes { break }
        }
        return LocalPairingState(open: false, expiresAt: Self.expiresAt)
    }

    func devices() async throws -> [LocalDevice] {
        pairs.map { [LocalDevice(name: $0, keyHash: Self.keyHash, pairedAt: Self.expiresAt, permissions: [])] } ?? []
    }

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] { [] }
    func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal { throw LocalTierError.failed("") }
    func terminate(_ id: String) async throws {}
    func forget(_ id: String) async throws {}
    func signal(_ id: String, _ signal: Int32, secret: String?) async throws {}
    func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws {}
    func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {}
    func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] { [:] }
    func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult { throw LocalTierError.failed("") }
    func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream { throw LocalTierError.failed("") }
}

struct FixedLaunchd: LaunchdControl {
    let pid: Int32?
    func job(label: String) async -> LaunchdJob { pid.map { .loaded(pid: $0) } ?? .notLoaded }
    func kickstart(label: String) async throws {}
}

struct PairRun {
    var output: CLIOutput
    var written: String
    var opened: Int
    var closed: Int

    static func run(_ arguments: [String], apiPort: UInt16?, linux: Bool, unitPID: Int32? = nil, statusFails: Bool = false,
                    pairs: String? = nil, expired: Bool = true, interrupt: Bool = false,
                    tailscale: TailscaleSnapshot = TailscaleSnapshot(status: DeviceAddressesTests.yoyoStatus)) async throws -> PairRun {
        let registry = InstanceTests.registry(layout: linux ? .linux : .macOS)
        defer { InstanceTests.cleanUp(registry) }
        var report = InstanceCLITests.report(instance: "beta", web: 7631, api: apiPort)
        report.name = "yoyo"
        report.uptimeSeconds = 4 * 3600 + 21 * 60
        let socket = PairingSocket(report: statusFails ? nil : report, pairs: pairs, waitsForClose: interrupt)
        let written = Transcript()
        let (interrupts, sigint) = AsyncStream<Void>.makeStream()
        // Ctrl-C once the header (with the waiting line) is out.
        let context = CLIContext(
            environment: [:], connect: { _, _ in socket },
            now: { expired ? PairingSocket.expiresAt : PairingSocket.expiresAt.addingTimeInterval(-30) },
            isInteractive: { true },
            write: { text in
                written.append(text)
                if interrupt, text.contains(DeviceAddresses.waitingLine) { sigint.yield() }
            },
            launchd: FixedLaunchd(pid: unitPID), lineage: { [1] }, registry: registry, tailscale: { tailscale },
            localHostName: { "yoyo" }, hasBonjour: !linux, interfaceAddresses: { DeviceAddressesTests.linuxInterfaces },
            interrupts: { interrupts })
        let output = await BelfryCLI.run(arguments, context: context)
        return PairRun(output: output, written: written.value, opened: socket.opened.withLock { $0 },
                       closed: socket.closed.withLock { $0 })
    }
}
