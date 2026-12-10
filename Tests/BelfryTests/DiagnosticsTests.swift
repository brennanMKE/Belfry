// DiagnosticsTests.swift

@testable import BelfryCLIKit
import BelfryClient
@testable import BelfryHost
import BelfryIdentity
@testable import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct LogTextTests {
    let fullHash = String(repeating: "0123456789abcdef", count: 4)

    @Test func theSubsystemIsConfiguredOnce() {
        #expect(BelfryLogging.defaultSubsystem == "Belfry")
        #expect(BelfryVariant.prod.logSubsystem == "co.sstools.Belfry")
        #expect(BelfryVariant.beta.logSubsystem == "co.sstools.Belfry.beta")
    }

    @Test func pairingLinesNeverCarryTheCodeOrTheWholeKey() {
        let code = "482913"
        let id = UUID().uuidString
        let lines = [
            LogText.pairingStarted(id, device: "Batty on book", pinHex: fullHash),
            LogText.pairingRequest(id, device: "Batty on book", pinHex: fullHash),
            LogText.pairingConfirmed(id, by: "server's user"),
            LogText.paired("Batty on book", pinHex: fullHash),
            LogText.pairingFailed(id, PairingCoordinator.reason(.storeFailed("/Users/x/secret/paired-devices.json"))),
            LogText.pairingOpened(seconds: 120),
            LogText.pairingClosed("expired"),
            LogText.tlsClient(pinHex: fullHash, admitted: "paired device \"book\""),
            LogText.tlsClient(pinHex: fullHash, admitted: nil),
        ]
        for line in lines {
            #expect(!line.contains(code))
            #expect(!line.contains(fullHash))
            #expect(!line.contains(id), "a pairing id is shortened")
            #expect(!line.contains("secret"))
        }
        #expect(lines[1].contains("pin 0123456789abcdef…") && lines[1].contains("\"Batty on book\""))
        #expect(lines[0].contains("pairing " + id.prefix(8)))
        #expect(lines[8].hasSuffix("refused: not paired and pairing is closed"))
    }

    @Test func peerNamesStayOnOneLine() {
        #expect(LogText.name("evil\nrefused 401: fake\u{1B}[0m") == "\"evil refused 401: fake [0m\"")
        #expect(LogText.name(String(repeating: "x", count: 200)).count == 66)
        #expect(LogText.name("say \"hi\"") == "\"say 'hi'\"")
    }

    @Test func terminalLinesNeverCarryCommandsOrPaths() {
        let terminal = TerminalInfo(id: "t9", title: "SECRET-TITLE", workingDirectory: "/Users/me/SECRET-DIR",
                                    command: "SECRET-COMMAND --token abc", pid: 42, createdAt: Date(), columns: 80, rows: 24,
                                    creator: .local(client: "kolo"), purpose: .agent)
        let created = LogText.terminalCreated(terminal)
        #expect(created == "terminal t9 created: terminal, purpose agent, by local client \"kolo\"")
        let device = TerminalInfo(id: "t1", title: "x", createdAt: Date(), columns: 80, rows: 24,
                                  creator: .device(name: "book", keyHash: fullHash))
        #expect(LogText.terminalCreated(device).contains("device \"book\" (pin 0123456789abcdef…)"))
        #expect(!LogText.terminalCreated(device).contains(fullHash))
        #expect(LogText.terminalExited("t9", code: 0, seconds: 3) == "terminal t9 exited with 0 after 3 s")
        #expect(LogText.terminalForgotten("t9", evicted: true).contains("evicted"))
        #expect(LogText.streamOpened("t9", role: .controller, client: nil) == "stream opened: t9 as controller by the server's user")
    }

    @Test func refusalsCarryTheReasonNotTheToken() {
        let token = "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJtZSJ9.c2ln"
        for error in [AccountError.missingToken, .malformedToken, .expired, .notOwner, .signInTooOld(maxAge: 300)] {
            let line = LogText.refused(error.response.status, "account: " + error.message)
            #expect(line.hasPrefix("refused 401: account: "))
            #expect(!line.contains(token))
        }
        let limit = BelfryLimitRefusal.terminalLimit(limit: 16, active: 16, scope: .agent,
                                                     usage: TerminalUsage(active: 16, activeLimit: 32, agentActive: 16, agentLimit: 16, createsRemaining: 3, refillSeconds: 10, server: ServerUsage(active: 16, limit: 128)))
        #expect(LogText.limitHit(limit, client: .local(client: "kolo")) == "limit hit by local client \"kolo\": \(limit.description)")
        #expect(LogText.refused(409, String(repeating: "x", count: 500)).count < 220)
    }
}

@Suite(.timeLimit(.minutes(1))) struct StatusRouteTests {
    static func report(name: String = "mini") -> BelfryStatusReport {
        BelfryStatusReport(variant: "beta", name: name, pid: 7, startedAt: Date(timeIntervalSince1970: 0), uptimeSeconds: 3725,
                           ports: .init(web: 7631, tailnet: 7630, api: 7632, socket: "/tmp/b.sock"),
                           key: .init(pinPrefix: "0123456789abcdef", protection: "secureEnclave"),
                           terminals: .init(running: 2, ended: 1, runningByPurpose: ["agent": 1, "interactive": 1]),
                           limits: .init(server: ServerUsage(active: 2, limit: 128), activePerCreator: 32, agentPerCreator: 16,
                                         createsPerMinute: 6, serverCreatesPerMinute: 30, observersPerTerminal: 8),
                           devices: [.init(name: "Batty on book", pinPrefix: "fedcba9876543210", permissions: ["observe", "control"],
                                           pairedAt: Date(timeIntervalSince1970: 0), dataConnections: [
                                               .init(connectedAt: Date(timeIntervalSince1970: 60), subscriptions: [
                                                   .init(channel: 1, service: "host", version: 1, topic: "host", paused: false),
                                                   .init(channel: 4, service: "git", version: 1, topic: "status", paused: true),
                                               ]),
                                           ])],
                           pairing: .init(open: false), account: .init(enabled: false),
                           platform: ServerPlatform(os: .macOS, osVersion: "26.1.0", architecture: "arm64", hostName: "mini"))
    }

    @Test func theLocalTierServesTheReport() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider(), status: { Self.report() })
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "belfry")
        #expect(try await client.serverStatus() == Self.report())
        try await server.stop()

        let none = try await LocalSocketServer.start(provider: EchoProvider())
        await #expect(throws: LocalTierError.failed("this server keeps no status")) {
            try await UnixSocketLocalTierClient(socketPath: none.path, client: "belfry").serverStatus()
        }
        try await none.stop()
    }

    @Test func statusAndDiagnosticsPrintIt() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider, status: { Self.report() })
        let fixture = CLIFixture(provider: provider, server: server)
        let text = await fixture.run(["status"])
        #expect(text.exitCode == .ok)
        #expect(text.stdout.hasPrefix("Belfry Beta \(BelfryVersion.string) on mini (variant beta), pid 7, up 1h 2m"))
        #expect(text.stdout.contains("  platform   macOS 26.1.0 arm64 on mini"))
        #expect(text.stdout.contains("  api        port 7632, mutual TLS on every interface"))
        #expect(text.stdout.contains("  key pin    0123456789abcdef… (Secure Enclave key)"))
        #expect(text.stdout.contains("  terminals  2 running (1 agent, 1 interactive), 1 ended"))
        #expect(text.stdout.contains("    Batty on book  fedcba9876543210…  observe,control"))
        #expect(text.stdout.contains("      data since "))
        #expect(text.stdout.contains(": 2 subscriptions (1 live, 1 paused)\n        1  host/1 host  live\n        4  git/1 status  paused\n"))
        #expect(text.stdout.contains("  data       1 connection, 2 subscriptions (1 live, 1 paused)\n"))
        #expect(text.stdout.contains("  account    binding off"))
        #expect(await fixture.run(["diagnostics"]).stdout == text.stdout)
        let json = await fixture.run(["diagnostics", "--json"])
        #expect(try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: Data(json.stdout.utf8)) == Self.report())

        // Inside a Belfry process, `status` is still that process's blob.
        let created = try await fixture.provider.createLocal(LocalCreateRequest(arguments: ["sh"]), for: .local("kolo"))
        let own = await fixture.run(["status"], env: ["BELFRY_TERMINAL_ID": created.id])
        #expect(own.exitCode == .ok && own.stdout.isEmpty)
        try await server.stop()
    }

    @Test func dataConnectionsAreOptionalOnTheWire() throws {
        var older = Self.report()
        older.devices?[0].dataConnections = nil
        let json = try BelfryJSON.encoder().encode(older)
        #expect(!String(decoding: json, as: UTF8.self).contains("dataConnections"))
        let decoded = try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: json)
        #expect(decoded == older && decoded.dataCounts == nil)
        #expect(Format.report(decoded).contains("  data ") == false)

        // A newer server's extra fields are ignored.
        var object = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(Self.report())) as? [String: Any])
        var devices = try #require(object["devices"] as? [[String: Any]])
        var connections = try #require(devices[0]["dataConnections"] as? [[String: Any]])
        var subscriptions = try #require(connections[0]["subscriptions"] as? [[String: Any]])
        subscriptions[0]["dialect"] = "macos"
        connections[0]["subscriptions"] = subscriptions
        connections[0]["bytesSent"] = 12
        devices[0]["dataConnections"] = connections
        object["devices"] = devices
        let newer = try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(newer == Self.report())
    }

    @Test func theKeyHashIsOptionalOnTheWire() throws {
        var report = Self.report()
        report.key?.keyHash = nil
        let json = try BelfryJSON.encoder().encode(report)
        #expect(!String(decoding: json, as: UTF8.self).contains("keyHash"))
        #expect(try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: json).key?.keyHash == nil)

        let hash = String(repeating: "ab", count: 32)
        report.key?.keyHash = hash
        let decoded = try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: BelfryJSON.encoder().encode(report))
        #expect(decoded.key == .init(pinPrefix: "0123456789abcdef", protection: "secureEnclave", keyHash: hash))
    }

    @Test func aHostReportsWhatItServesAndNoSecrets() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await RunningHost.with(prepare: { folder in
            let devices = try FilePairedDeviceStore(url: URL(fileURLWithPath: folder + "/paired-devices.json"))
            try devices.save(PairedDevice(pin: book.pin, name: "book", pairedAt: Date()))
        }) { running in
            let local = UnixSocketLocalTierClient(socketPath: running.ready.socketPath, client: "agent")
            let created = try await local.create(LocalCreateRequest(arguments: ["cat"]))
            let report = try await local.serverStatus()
            let serverPin = try #require(running.host.identity?.pin)
            #expect(report.variant == "prod" && report.name == "mini" && report.pid == getpid())
            #expect(report.version == BelfryVersion.string)
            #expect(report.origin == "http://localhost")
            #expect(report.platform == ServerPlatform.current())
            #expect(report.ports.api == running.ready.apiPort && report.ports.socket == running.ready.socketPath)
            #expect(report.ports.web != nil && report.ports.web != 0)
            #expect(report.key == .init(pinPrefix: String(serverPin.hex.prefix(16)), protection: "software", keyHash: serverPin.hex))
            #expect(report.terminals.running == 1 && report.terminals.runningByPurpose == ["agent": 1])
            #expect(report.limits.server == ServerUsage(active: 1, limit: 128))
            #expect(report.devices?.map(\.name) == ["book"])
            #expect(report.devices?.first?.pinPrefix == String(book.pin.hex.prefix(16)))
            #expect(report.devices?.first?.dataConnections == [])
            #expect(report.dataCounts.map { [$0.connections, $0.live, $0.paused] } == [0, 0, 0])
            #expect(report.pairing == .init(open: false))
            #expect(report.account == .init(enabled: false))

            let json = String(decoding: try BelfryJSON.encoder().encode(report), as: UTF8.self)
            // The server's own key hash is public (pairing sends it) and lets a Mac recognise itself;
            // device keys stay as prefixes.
            #expect(json.contains("\"keyHash\":\"\(serverPin.hex)\""))
            #expect(!json.contains(book.pin.hex))
            #expect(!json.contains(created.secrets.control.value) && !json.contains(created.secrets.status.value))
            try await local.terminate(created.terminal.id)
        }
    }
}
