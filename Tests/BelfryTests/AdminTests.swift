// AdminTests.swift

import BelfryCLIKit
import BelfryClient
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Darwin
import Foundation
import Synchronization
import Testing

final class Transcript: Sendable {
    private let text = Mutex("")
    func append(_ more: String) { text.withLock { $0 += more } }
    var value: String { text.withLock { $0 } }
}

/// The CLI over a host's real socket, as a person at a terminal (or not).
struct AdminCLI {
    let socket: String
    var interactive = true
    var answers: [String] = []

    func run(_ arguments: [String], written: Transcript? = nil,
             onWrite: @escaping @Sendable (String) -> Void = { _ in }) async -> CLIOutput {
        let lines = Mutex(answers)
        let interactive = self.interactive
        let context = CLIContext(environment: ["BELFRY_SOCKET": socket], isInteractive: { interactive },
                                 write: { text in
                                     written?.append(text)
                                     onWrite(text)
                                 },
                                 readLine: { lines.withLock { $0.isEmpty ? nil : $0.removeFirst() } })
        return await BelfryCLI.run(arguments, context: context)
    }
}

@Suite(.timeLimit(.minutes(1))) struct AdminTests {
    @Test func theCLIOpensConfirmsAndManagesDevices() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath)
            let book = try DeviceIdentity.ephemeral(name: "book")

            let opened = await cli.run(["pair", "open", "--for", "60", "--json"])
            #expect(opened.exitCode == .ok)
            #expect(try BelfryJSON.decoder().decode(LocalPairingState.self, from: Data(opened.stdout.utf8)).open)
            #expect(await running.host.pairing?.isOpen == true)

            let started = try await BelfryPairing.start(baseURL: running.apiURL, identity: book, deviceName: "Batty on book")
            let listed = await cli.run(["pair", "list", "--json"])
            let state = try BelfryJSON.decoder().decode(LocalPairingState.self, from: Data(listed.stdout.utf8))
            let request = try #require(state.requests.first)
            #expect(state.requests.count == 1)
            #expect(request.code == started.code && request.deviceName == "Batty on book" && request.keyHash == book.pin.hex)
            let text = await cli.run(["pair", "list"])
            #expect(text.stdout.contains("\(request.id)\tBatty on book\t\(book.pin.hex.prefix(16))\t\(started.code)"))

            let confirmed = await cli.run(["pair", "confirm", request.id])
            #expect(confirmed.stdout == "confirmed; waiting for the other device to confirm too\n")
            let server = try await started.confirm()
            #expect(server.pin == running.host.identity?.pin)
            #expect(await running.host.pairing?.isOpen == false)

            let prefix = String(book.pin.hex.prefix(8))
            let devices = await cli.run(["devices"])
            #expect(devices.stdout.contains("\(book.pin.hex.prefix(16))\tBatty on book\tcontrolOwn,observeOthers,logs\t"))
            let changed = await cli.run(["devices", "permissions", prefix, "+observeLocal", "-controlOwn", "-logs"])
            #expect(changed.exitCode == .ok)
            #expect(changed.stdout == "observeOthers observeLocal\n")
            #expect(running.host.devices?.device(for: book.pin)?.permissions == [.observeOthers, .observeLocal])
            #expect(await cli.run(["devices", "permissions", prefix]).stdout == "observeOthers observeLocal\n")
            let logs = await cli.run(["devices", "permissions", prefix, "+logs", "--json"])
            #expect(try BelfryJSON.decoder().decode(LocalDevice.self, from: Data(logs.stdout.utf8)).permissions
                == ["observeOthers", "observeLocal", "logs"])
            #expect(running.host.devices?.device(for: book.pin)?.permissions == [.observeOthers, .observeLocal, .logs])
            let unknown = await cli.run(["devices", "permissions", prefix, "+root"])
            #expect(unknown.exitCode == .failed && unknown.stderr.contains("unknown permission root"))
            #expect(await cli.run(["devices", "permissions", "ffff"]).exitCode == .notFound)

            let unpaired = await cli.run(["devices", "unpair", prefix])
            #expect(unpaired.stdout == "unpaired Batty on book\n")
            #expect(running.host.devices?.device(for: book.pin) == nil)
            #expect(await cli.run(["devices", "--json"]).stdout == "[]\n")
        }
    }

    @Test func aRejectedRequestFailsOnTheOtherDevice() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath)
            _ = await cli.run(["pair", "open"])
            let book = try DeviceIdentity.ephemeral(name: "book")
            let started = try await BelfryPairing.start(baseURL: running.apiURL, identity: book, deviceName: "book")
            let state = try BelfryJSON.decoder().decode(LocalPairingState.self,
                                                        from: Data(await cli.run(["pair", "list", "--json"]).stdout.utf8))
            let id = try #require(state.requests.first?.id)
            #expect(await cli.run(["pair", "reject", id]).stdout == "rejected\n")
            await #expect(throws: (any Error).self) { try await started.confirm() }
            #expect(running.host.devices?.device(for: book.pin) == nil)
            #expect(await cli.run(["pair", "reject", id]).exitCode == .failed)
            #expect(await cli.run(["pair", "close"]).exitCode == .ok)
            #expect(await cli.run(["pair", "list"]).stdout == "pairing closed\n")
        }
    }

    @Test func pairAsksAboutEachRequestAndEndsWhenPaired() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath, answers: ["y"])
            let (opened, open) = AsyncStream<Void>.makeStream()
            let written = Transcript()
            let session = Task {
                await cli.run(["pair", "--for", "60"], written: written) { text in
                    if text.hasPrefix("pairing open until") { open.yield() }
                }
            }
            for await _ in opened { break }
            let book = try DeviceIdentity.ephemeral(name: "book")
            let started = try await BelfryPairing.start(baseURL: running.apiURL, identity: book, deviceName: "Batty on book")
            _ = try await started.confirm()
            let result = await session.value
            #expect(result.exitCode == .ok)
            let transcript = written.value
            #expect(transcript.contains("\"Batty on book\" (\(book.pin.hex.prefix(16))…) shows code \(started.code)."))
            #expect(transcript.contains("Does the other device show \(started.code) too? [y/N] "))
            #expect(transcript.hasSuffix("paired \"Batty on book\"\n"))
            #expect(running.host.devices?.device(for: book.pin) != nil)
        }
    }

    @Test func pairRejectsWhenThePersonSaysNo() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath, answers: ["n"])
            let (opened, open) = AsyncStream<Void>.makeStream()
            let written = Transcript()
            let session = Task {
                await cli.run(["pair"], written: written) { text in
                    if text.hasPrefix("pairing open until") { open.yield() }
                }
            }
            for await _ in opened { break }
            let book = try DeviceIdentity.ephemeral(name: "book")
            let started = try await BelfryPairing.start(baseURL: running.apiURL, identity: book, deviceName: "book")
            await #expect(throws: (any Error).self) { try await started.confirm() }
            try await running.host.pairing?.close()
            #expect(await session.value.exitCode == .ok)
            let transcript = written.value
            #expect(transcript.contains("rejected\n") && transcript.hasSuffix("pairing window closed\n"))
            #expect(running.host.devices?.device(for: book.pin) == nil)
        }
    }

    @Test func agentsAndScriptsAreRefused() async throws {
        try await RunningHost.with { running in
            let socket = running.ready.socketPath
            // Not at a terminal: the CLI refuses before sending anything.
            let script = await AdminCLI(socket: socket, interactive: false).run(["pair", "open"])
            #expect(script.exitCode == .failed)
            #expect(script.stderr.contains("`belfry pair` needs a person"))
            #expect(await AdminCLI(socket: socket, interactive: false).run(["devices"]).exitCode == .ok)
            #expect(await AdminCLI(socket: socket, interactive: false).run(["devices", "unpair", "abcd"]).exitCode == .failed)

            // Any other client name, as an agent's own client would send.
            let agent = UnixSocketLocalTierClient(socketPath: socket, client: "kolo")
            await #expect(throws: LocalTierError.self) { try await agent.openPairing(seconds: nil) }
            do {
                _ = try await agent.pairingState(waitingUnlessChangedFrom: nil)
                Issue.record("a non-admin client read the pairing codes")
            } catch LocalTierError.refused(let why) {
                #expect(why.contains("run by a person in a terminal"))
            }
            #expect(await running.host.pairing?.isOpen == false)
        }
    }

    @Test func aProcessInsideAnAgentTerminalIsRefused() async throws {
        let provider = EchoProvider()
        let devices = InMemoryPairedDeviceStore()
        let serverPin = try DeviceIdentity.ephemeral(name: "server").pin
        let pairing = PairingCoordinator(serverName: "mini", serverPin: serverPin, devices: devices)
        let api = BelfryServer(configuration: .init(info: ServerInfo(name: "mini", serverVersion: "0", keyHash: serverPin.hex)),
                               provider: provider, devices: devices, pairing: pairing)
        let server = try await LocalSocketServer.start(provider: provider, api: api)
        let admin = UnixSocketLocalTierClient(socketPath: server.path, client: BelfryLocalAdmin.client)

        // This test process stands in for one running in a terminal, first an interactive one.
        let terminal = try await provider.create(CreateTerminalRequest(command: "zsh", purpose: .interactive), for: .local("browser"))
        await provider.setPID(terminal.id, getppid())
        #expect(try await admin.openPairing(seconds: 30).open)

        let agentTerminal = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], purpose: .agent), for: .local("kolo"))
        await provider.setPID(agentTerminal.id, getppid())
        do {
            _ = try await admin.pairingState(waitingUnlessChangedFrom: nil)
            Issue.record("a process inside an agent terminal read the pairing codes")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("inside agent terminal \(agentTerminal.id)"))
        }
        await #expect(throws: LocalTierError.self) { try await admin.closePairing() }
        #expect(await pairing.isOpen)
        try await server.stop()
    }

    @Test func theCheckWalksTheCallersParents() async throws {
        let lineage = ProcessAncestry.lineage(of: getpid())
        #expect(lineage.first == getpid())
        #expect(lineage.contains(getppid()) || getppid() == 1)
        #expect(!lineage.contains(1))

        let provider = EchoProvider()
        let agent = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], purpose: .agent), for: .local("kolo"))
        await provider.setPID(agent.id, getpid())
        await #expect(throws: PTYProviderError.self) {
            try await LocalAdmin.check(client: BelfryLocalAdmin.client, secret: nil, peerPID: getpid(), provider: provider)
        }
        try await provider.terminate(agent.id, by: .local("kolo"))
        try await LocalAdmin.check(client: BelfryLocalAdmin.client, secret: nil, peerPID: getpid(), provider: provider)
        await #expect(throws: PTYProviderError.self) {
            try await LocalAdmin.check(client: BelfryLocalAdmin.client, secret: "s3cret", peerPID: getpid(), provider: provider)
        }
        await #expect(throws: PTYProviderError.self) {
            try await LocalAdmin.check(client: "belfry", secret: nil, peerPID: getpid(), provider: provider)
        }
        await #expect(throws: PTYProviderError.self) {
            try await LocalAdmin.check(client: BelfryLocalAdmin.client, secret: nil, peerPID: nil, provider: provider)
        }
    }
}
