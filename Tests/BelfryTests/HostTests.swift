// HostTests.swift

import BelfryCLIKit
import BelfryClient
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
import BelfryWeb
import Darwin
import Foundation
import Testing

@Suite struct VariantTests {
    @Test func eachVariantHasItsOwnPortsFolderAndNames() {
        #expect(BelfryVariant.prod.webPort == 7621)
        #expect(BelfryVariant.prod.tailnetPort == 7620)
        #expect(BelfryVariant.prod.apiPort == 7622)
        #expect(BelfryVariant.prod.dataFolder.lastPathComponent == "Belfry")
        #expect(BelfryVariant.prod.socketPath.hasSuffix("/Belfry/run/belfry.sock"))
        #expect(BelfryVariant.prod.logSubsystem == "co.sstools.Belfry")
        #expect(BelfryVariant.prod.cliExecutableName == "belfry")

        #expect(BelfryVariant.beta.webPort == 7631)
        #expect(BelfryVariant.beta.tailnetPort == 7630)
        #expect(BelfryVariant.beta.apiPort == 7632)
        #expect(BelfryVariant.beta.dataFolder.lastPathComponent == "co.sstools.Belfry.beta")
        #expect(BelfryVariant.beta.socketPath.hasSuffix("/co.sstools.Belfry.beta/run/belfry.sock"))
        #expect(BelfryVariant.beta.logSubsystem == "co.sstools.Belfry.beta")
        #expect(BelfryVariant.beta.launchAgentLabel == "co.sstools.Belfry.beta.host")
        #expect(BelfryVariant.beta.hostExecutableName == "belfry-host-beta")
        #expect(BelfryVariant.beta.cliExecutableName == "belfry-beta")
    }

    /// Beta runs beside prod on one Mac, so it must never default to anything of prod's.
    @Test func betaSharesNothingWithProd() {
        let prod = BelfryVariant.prod, beta = BelfryVariant.beta
        #expect(Set([prod.webPort, prod.tailnetPort, prod.apiPort]).isDisjoint(with: [beta.webPort, beta.tailnetPort, beta.apiPort]))
        #expect(prod.dataFolder != beta.dataFolder)
        #expect(!beta.dataFolder.path.hasPrefix(prod.dataFolder.path + "/"))
        #expect(!prod.dataFolder.path.hasPrefix(beta.dataFolder.path + "/"))
        #expect(prod.socketPath != beta.socketPath)
        #expect(prod.logSubsystem != beta.logSubsystem)
        #expect(prod.launchAgentLabel != beta.launchAgentLabel)
        #expect(prod.bundleIdentifier != beta.bundleIdentifier)
        #expect(prod.displayName != beta.displayName)
        #expect(prod.hostExecutableName != beta.hostExecutableName)
        #expect(prod.cliExecutableName != beta.cliExecutableName)
        #expect(prod.rawValue != beta.rawValue)
        let registry = InstanceTests.registry()
        let prodOptions = try? HostOptions.parse([], variant: .prod, registry: registry)
        let betaOptions = try? HostOptions.parse([], variant: .beta, registry: registry)
        #expect(prodOptions?.socketPath != betaOptions?.socketPath && prodOptions?.data != betaOptions?.data)
        #expect(HostOptions.usage(.beta).hasPrefix("usage: belfry-host-beta"))
        #expect(!HostOptions.usage(.beta).contains("7621") && !HostOptions.usage(.beta).contains("7622"))
    }

    @Test func optionDefaultsComeFromTheVariant() throws {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let registry = InstanceTests.registry(home: home)
        for variant in BelfryVariant.allCases {
            let options = try HostOptions.parse([], variant: variant, registry: registry)
            #expect(options.instance == variant.rawValue)
            #expect(options.port == variant.webPort)
            #expect(options.tailnetPort == variant.tailnetPort)
            #expect(options.apiPort == variant.apiPort)
            if variant == .beta || !FileManager.default.fileExists(atPath: home.path + "/Library/Application Support/co.sstools.Belfry/.migrated-from-legacy") {
                #expect(options.data == variant.dataFolder)
                #expect(options.socketPath == variant.socketPath)
            }
            #expect(options.advertise && !options.apiOff && !options.pair && options.oidcIssuer == nil)
        }
    }

    @Test func parsesTheAPIFlags() throws {
        let options = try HostOptions.parse(["--api-port", "0", "--no-advertise", "--pair", "--data", "/tmp/x",
                                             "--oidc-issuer", "https://id.example", "--oidc-audience", "belfry"],
                                            variant: .prod, registry: InstanceTests.registry())
        #expect(options.apiPort == 0)
        #expect(!options.advertise && options.pair)
        #expect(options.socketPath == "/tmp/x/run/belfry.sock")
        #expect(options.oidcIssuer == "https://id.example" && options.oidcAudience == "belfry")
        #expect(try HostOptions.parse(["--api-off"], variant: .prod, registry: InstanceTests.registry()).apiOff)
        #expect(throws: HostOptions.ParseError.oidcNeedsBoth) { try HostOptions.parse(["--oidc-issuer", "x"], variant: .prod, registry: InstanceTests.registry()) }
        #expect(throws: HostOptions.ParseError.badValue("--api-port", "99999")) {
            try HostOptions.parse(["--api-port", "99999"], variant: .prod, registry: InstanceTests.registry())
        }
        #expect(throws: HostOptions.ParseError.unknown("--variant")) { try HostOptions.parse(["--variant", "beta"], variant: .prod, registry: InstanceTests.registry()) }
    }

    @Test func expandsATildeInTheDataAndSocketPaths() throws {
        let options = try HostOptions.parse(["--data", "~/Library/Application Support/co.sstools.Belfry"], variant: .prod, registry: InstanceTests.registry())
        #expect(options.data.path == NSHomeDirectory() + "/Library/Application Support/co.sstools.Belfry")
        #expect(options.socketPath == NSHomeDirectory() + "/Library/Application Support/co.sstools.Belfry/run/belfry.sock")
        #expect(try HostOptions.parse(["--socket", "~/s.sock"], variant: .beta, registry: InstanceTests.registry()).socketPath == NSHomeDirectory() + "/s.sock")
    }

    @Test func txtCarriesTheVariant() throws {
        let keyHash = String(repeating: "ab", count: 32)
        let beta = BelfryServiceTXT(protocolRange: 1...1, keyHash: keyHash, variant: .beta)
        #expect(beta.pairs["variant"] == "beta")
        #expect(BelfryServiceTXT(recordData: beta.recordData) == beta)
        #expect(BelfryServiceTXT(recordData: beta.recordData)?.variant == .beta)
        #expect(BelfryServiceTXT(keyHash: keyHash).pairs["variant"] == "prod")
        // Servers from before the key are prod; a value this build doesn't know is nil.
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "ab"])?.variant == .prod)
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "ab", "variant": "BETA"])?.variant == .beta)
        let future = try #require(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "ab", "variant": "nightly"]))
        #expect(future.variant == nil)
        #expect(future.pairs["variant"] == nil)
    }
}

/// belfry-host's servers in-process: temporary data, loopback, ephemeral ports, a real shell.
struct RunningHost {
    let host: BelfryHost
    let ready: BelfryHost.Ready
    let folder: String
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>

    static func makeFolder() throws -> String {
        let folder = NSTemporaryDirectory() + "bh-" + UUID().uuidString.prefix(8)
        guard mkdir(folder, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return folder
    }

    static func configuration(folder: String, limits: TerminalLimits = TerminalLimits()) -> HostConfiguration {
        HostConfiguration(
            variant: .prod, serverName: "mini", data: URL(fileURLWithPath: folder), webPort: 0,
            relyingParty: WebAuthnRelyingParty(id: "localhost", origin: "http://localhost"), owner: nil,
            api: .init(host: "127.0.0.1", port: 0, keyProtection: .software, advertise: false),
            limits: limits,
            shell: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                         homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    static func start(_ configuration: HostConfiguration, folder: String) async throws -> RunningHost {
        let host = try BelfryHost(configuration: configuration)
        let (events, ready) = AsyncStream<BelfryHost.Ready>.makeStream()
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { ready.finish() }
            try await host.run(onEvent: { event in
                if case .ready(let value) = event { ready.yield(value) }
            }, until: {
                for await _ in stopped { return }
            })
        }
        var iterator = events.makeAsyncIterator()
        guard let value = await iterator.next() else {
            try await task.value
            throw LoopbackError.notListening
        }
        return RunningHost(host: host, ready: value, folder: folder, stop: stop, task: task)
    }

    static func with(limits: TerminalLimits = TerminalLimits(), prepare: (String) throws -> Void = { _ in },
                     _ body: (RunningHost) async throws -> Void) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try prepare(folder)
        let running = try await start(configuration(folder: folder, limits: limits), folder: folder)
        do {
            try await body(running)
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    var apiURL: URL { URL(string: "https://127.0.0.1:\(ready.apiPort!)")! }

    func shutdown() async throws {
        stop.yield()
        stop.finish()
        try await task.value
    }
}

@Suite(.timeLimit(.minutes(1))) struct HostTests {
    /// What belfry-host serves; `logs/1` only when this user may read the log.
    static let hostCapabilities = ["host/1", ServerCapability.hostThermalSensors, "processes/1", ServerCapability.processesWorkingDirectory, "files/1", "git/1", ServerCapability.gitRescan]
        + (BelfryHost.userReadsSystemLog() ? ["logs/1+macos", ServerCapability.logsShowUntil] : [])

    @Test func theDeviceKeyAndPairingsLiveInTheDataFolder() throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let first = try BelfryHost(configuration: RunningHost.configuration(folder: folder))
        let second = try BelfryHost(configuration: RunningHost.configuration(folder: folder))
        #expect(first.identity?.pin == second.identity?.pin)
        #expect(first.keyProtection == .software)
        #expect(first.api?.configuration.info.keyHash == first.identity?.pin.hex)
        #expect(first.api?.limiter === first.limiter && first.web.limiter === first.limiter)
        #expect(first.api?.dataHub.capabilities == Self.hostCapabilities)
        #expect(FileManager.default.fileExists(atPath: folder + "/device.key"))

        var off = RunningHost.configuration(folder: folder)
        off.api = nil
        let none = try BelfryHost(configuration: off)
        #expect(none.api == nil && none.pairing == nil && none.identity == nil)
    }

    @Test func startingGrantsLogsToDevicesPairedBeforeItOnce() throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let pin = KeyPin(hex: String(repeating: "c", count: 64))
        try Data(#"[{"name": "book", "pairedAt": "2026-12-01T10:00:00Z", "permissions": 3, "pin": {"hex": "\#(pin.hex)"}}]"#.utf8)
            .write(to: URL(fileURLWithPath: folder + "/paired-devices.json"))

        let first = try BelfryHost(configuration: RunningHost.configuration(folder: folder))
        #expect(first.devices?.device(for: pin)?.permissions == [.controlOwn, .observeOthers, .logs])
        try first.api?.setPermissions([.controlOwn, .observeOthers], for: pin)

        let second = try BelfryHost(configuration: RunningHost.configuration(folder: folder))
        #expect(second.devices?.device(for: pin)?.permissions == [.controlOwn, .observeOthers])
    }

    @Test func aSecondDevicePairsOverTLSThenUsesARealShell() async throws {
        try await RunningHost.with { running in
            let host = running.host
            let pairing = try #require(host.pairing)
            let serverPin = try #require(host.identity?.pin)
            let book = try DeviceIdentity.ephemeral(name: "book")

            // An unpaired key fails the handshake while the window is shut.
            let early = BelfryClient(baseURL: running.apiURL, serverPin: serverPin, identity: book)
            await #expect(throws: (any Error).self) { try await early.info() }

            let events = await pairing.events()
            await pairing.open()
            let serverSide = Task {
                var iterator = events.makeAsyncIterator()
                guard case .request(let request) = await nextEvent(&iterator, where: {
                    if case .request = $0 { true } else { false }
                }) else { return "" }
                try await pairing.confirm(request.id)
                return request.code
            }
            let started = try await BelfryPairing.start(baseURL: running.apiURL, identity: book, deviceName: "Batty on book")
            #expect(started.serverPin == serverPin)
            #expect(started.serverName == "mini")
            let server = try await started.confirm()
            #expect(try await serverSide.value == started.code)
            #expect(server.pin == serverPin)
            let saved = try FilePairedDeviceStore(url: URL(fileURLWithPath: running.folder + "/paired-devices.json"))
            #expect(saved.device(for: book.pin)?.name == "Batty on book")

            let client = BelfryClient(baseURL: running.apiURL, serverPin: started.serverPin, identity: book)
            let info = try await client.info()
            #expect(info.keyHash == serverPin.hex)
            #expect(info.platform == ServerPlatform.current() && info.platform?.os == .macOS)
            #expect(info.capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalRecords]
                + Self.hostCapabilities + [ServerCapability.serverInstanceID, ServerCapability.serverInstance, ServerCapability.pairingPIN])
            #expect(info.instance == "prod")
            let created = try await client.create(CreateTerminalRequest(command: "cat"))
            #expect(created.creator == .device(name: "Batty on book", keyHash: book.pin.hex))
            #expect(try await client.terminals().map(\.id).contains(created.id))

            let stream = client.stream(created.id, role: .controller)
            let frames = FrameReader(stream)
            try await stream.send(.input(Data("hello host\n".utf8)))
            var text = ""
            while text.components(separatedBy: "hello host").count < 3 {
                if case .output(let bytes) = try await frames.next() { text += String(decoding: bytes, as: UTF8.self) }
            }

            guard case .text(let output) = try await client.output(created.id, lines: 10) else {
                Issue.record("expected text output")
                return
            }
            #expect(output.text.contains("hello host"))

            try await client.terminate(created.id)
            while true {
                if case .exited = try await frames.next() { break }
            }
            stream.close()
        }
    }

    @Test func advertisesTheAPIWithItsVariant() async throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        var configuration = RunningHost.configuration(folder: folder)
        configuration.serverName = "belfry-test-\(UUID().uuidString.prefix(8))"
        configuration.api?.advertise = true
        configuration.api?.advertiseScope = .localOnly
        var events = BelfryBrowser.browse(scope: .localOnly).makeAsyncIterator()
        let running = try await RunningHost.start(configuration, folder: folder)
        do {
            var found: DiscoveredServer?
            while found == nil, let event = try await events.next() {
                if case .found(let server) = event, server.name == configuration.serverName { found = server }
            }
            let server = try #require(found)
            #expect(server.port == running.ready.apiPort)
            let txt = try #require(server.txt)
            #expect(txt.variant == .prod)
            #expect(txt.mayMatch(keyHash: try #require(running.host.identity?.pin.hex)))
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func limitsAreSharedByTheLocalTierAndTheAPI() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let limits = TerminalLimits(activeServer: 1)
        try await RunningHost.with(limits: limits, prepare: { folder in
            let devices = try FilePairedDeviceStore(url: URL(fileURLWithPath: folder + "/paired-devices.json"))
            try devices.save(PairedDevice(pin: book.pin, name: "book", pairedAt: Date()))
        }) { running in
            let serverPin = try #require(running.host.identity?.pin)
            let client = BelfryClient(baseURL: running.apiURL, serverPin: serverPin, identity: book)
            #expect(try await client.device().usage?.server == ServerUsage(active: 0, limit: 1))

            let local = UnixSocketLocalTierClient(socketPath: running.ready.socketPath, client: "agent")
            let created = try await local.create(LocalCreateRequest(arguments: ["cat"]))
            #expect(try await client.device().usage?.server == ServerUsage(active: 1, limit: 1))

            do {
                _ = try await client.create(CreateTerminalRequest(command: "cat"))
                Issue.record("the API ignored the local tier's terminal")
            } catch BelfryClientError.limit(.terminalLimit(limit: 1, active: 1, scope: .server, _)) {
            }
            try await local.terminate(created.terminal.id)
        }
    }
}
