// AdminTests.swift

#if os(macOS)
@testable import BelfryCLIKit
import BelfryClient
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct AdminTests {
    @Test func theCLIOpensPairsByPINAndManagesDevices() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath)
            let book = try DeviceIdentity.ephemeral(name: "book")

            let opened = await cli.run(["pair", "open", "--for", "60", "--json"])
            #expect(opened.exitCode == .ok)
            #expect(try BelfryJSON.decoder().decode(LocalPairingState.self, from: Data(opened.stdout.utf8)).open)
            #expect(await running.host.pairing?.isOpen == true)

            let started = try await BelfryPINPairing.start(baseURL: running.apiURL, identity: book, deviceName: "Batty on book")
            let listed = await cli.run(["pair", "list", "--json"])
            let state = try BelfryJSON.decoder().decode(LocalPairingState.self, from: Data(listed.stdout.utf8))
            let pin = try #require(state.pin)
            #expect(pin.id == started.pairingID && pin.deviceName == "Batty on book" && pin.keyHash == book.pin.hex)
            #expect(pin.pin == (await running.host.pairing?.currentPIN) && pin.triesLeft == 3)
            #expect(!listed.stdout.contains("\"requests\""), "no code-comparison requests on the wire")
            let text = await cli.run(["pair", "list"])
            #expect(text.stdout.contains("\"Batty on book\" (\(book.pin.hex.prefix(16))…) pairs by PIN \(pin.pin), 3 tries left"))

            let server = try await started.submit(pin: pin.pin)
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
            let others = await cli.run(["devices", "permissions", prefix, "+controlOwn", "+controlOthers"])
            #expect(others.stdout == "controlOwn observeOthers observeLocal logs controlOthers\n")
            #expect(running.host.devices?.device(for: book.pin)?.permissions.contains(.controlOthers) == true)
            #expect(await cli.run(["devices"]).stdout.contains("\tcontrolOwn,observeOthers,observeLocal,logs,controlOthers\t"))
            #expect(await cli.run(["devices", "permissions", prefix, "-controlOthers"]).stdout
                == "controlOwn observeOthers observeLocal logs\n")
            let unknown = await cli.run(["devices", "permissions", prefix, "+root"])
            #expect(unknown.exitCode == .failed && unknown.stderr.contains("unknown permission root"))
            #expect(await cli.run(["devices", "permissions", "ffff"]).exitCode == .notFound)

            let unpaired = await cli.run(["devices", "unpair", prefix])
            #expect(unpaired.stdout == "unpaired Batty on book\n")
            #expect(running.host.devices?.device(for: book.pin) == nil)
            #expect(await cli.run(["devices", "--json"]).stdout == "[]\n")
        }
    }

    @Test func theCodeVerbsAreGoneAndCloseEndsAPINPairing() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath)
            _ = await cli.run(["pair", "open"])
            for verb in ["confirm", "reject"] {
                let gone = await cli.run(["pair", verb, "3F2A1C0E"])
                #expect(gone.exitCode == .usage && gone.stderr.contains("pair takes open, list or close"))
            }
            let book = try DeviceIdentity.ephemeral(name: "book")
            let started = try await BelfryPINPairing.start(baseURL: running.apiURL, identity: book, deviceName: "book")
            let pin = try #require(await running.host.pairing?.currentPIN)
            #expect(await cli.run(["pair", "close"]).exitCode == .ok)
            await #expect(throws: (any Error).self) { _ = try await started.submit(pin: pin) }
            #expect(running.host.devices?.device(for: book.pin) == nil)
            #expect(await cli.run(["pair", "list"]).stdout == "pairing closed\n")
        }
    }

    @Test func pairShowsThePINLargeAndANewOneAndEndsWhenPaired() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath)
            let (opened, open) = AsyncStream<Void>.makeStream()
            let (changes, change) = AsyncStream<String>.makeStream()
            let written = Transcript()
            let session = Task {
                await cli.run(["pair", "--for", "60"], written: written) { text in
                    if text.contains(DeviceAddresses.waitingLine) { open.yield() }
                    if text.contains("PIN"), !text.contains(DeviceAddresses.waitingLine) { change.yield(text) }
                }
            }
            for await _ in opened { break }
            var shown = changes.makeAsyncIterator()
            let book = try DeviceIdentity.ephemeral(name: "book")
            let pairing = try await BelfryPINPairing.start(baseURL: running.apiURL, identity: book, deviceName: "Batty on book")
            let first = try #require(await shown.next())
            let pin = try #require(await running.host.pairing?.currentPIN)
            #expect(first.hasPrefix("\"Batty on book\" (\(book.pin.hex.prefix(16))…) wants to pair. Type this PIN on it:\n"))
            #expect(first.contains("PIN \(pin.map(String.init).joined(separator: " ")) (3 tries)"))
            #expect(first.contains("\u{2588}\u{2588}"))

            // Three wrong tries: the count, then a new PIN, shown large again.
            let wrong = pin == "0000" ? "0001" : "0000"
            _ = try? await pairing.submit(pin: wrong)
            #expect(await shown.next() == "wrong PIN on \"Batty on book\": 2 tries left\n")
            _ = try? await pairing.submit(pin: wrong)
            #expect(await shown.next() == "wrong PIN on \"Batty on book\": 1 try left\n")
            await #expect(throws: BelfryPINPairingError.newPIN) { _ = try await pairing.submit(pin: wrong) }
            let renewed = try #require(await shown.next())
            let newPIN = try #require(await running.host.pairing?.currentPIN)
            #expect(renewed.hasPrefix("Too many wrong tries. New PIN for \"Batty on book\":\n"))
            #expect(renewed.contains("PIN \(newPIN.map(String.init).joined(separator: " ")) (3 tries)"))

            let server = try await pairing.submit(pin: newPIN)
            #expect(server.pin == running.host.identity?.pin)
            #expect(await session.value.exitCode == .ok)
            #expect(written.value.hasSuffix("Paired \"Batty on book\". Pairing is closed; the server keeps running.\n"))
            #expect(running.host.devices?.device(for: book.pin)?.name == "Batty on book")
        }
    }

    @Test func pairListShowsWhoPairsByPIN() {
        let pin = LocalPINPairing(id: "p", deviceName: "book", keyHash: String(repeating: "ab", count: 32), pin: "0429",
                                  triesLeft: 1, pinsLeft: 2)
        let text = Command.describe(LocalPairingState(open: true, expiresAt: Date(timeIntervalSince1970: 0), pin: pin))
        #expect(text.hasSuffix("\n\"book\" (abababababababab…) pairs by PIN 0429, 1 try left\n"))
        #expect(Command.describePINChange(from: pin, to: nil) == "\"book\" stopped pairing\n")
    }

    @Test func pairEndsWhenTheWindowClosesWithoutADevice() async throws {
        try await RunningHost.with { running in
            let cli = AdminCLI(socket: running.ready.socketPath)
            let (opened, open) = AsyncStream<Void>.makeStream()
            let written = Transcript()
            let session = Task {
                await cli.run(["pair"], written: written) { text in
                    if text.contains(DeviceAddresses.waitingLine) { open.yield() }
                }
            }
            for await _ in opened { break }
            await running.host.pairing?.close()
            #expect(await session.value.exitCode == .ok)
            #expect(written.value.hasSuffix("Pairing window closed; the server keeps running. Run this again to pair.\n"))
            #expect(running.host.devices?.all().isEmpty == true)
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
                Issue.record("a non-admin client read the pairing PIN")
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
            Issue.record("a process inside an agent terminal read the pairing PIN")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("inside agent terminal \(agentTerminal.id)"))
        }
        await #expect(throws: LocalTierError.self) { try await admin.closePairing() }
        #expect(await pairing.isOpen)
        try await server.stop()
    }

    @Test func aTerminalCreatedFromInsideAnAgentTerminalCountsAsOne() async throws {
        let provider = EchoProvider()
        let devices = InMemoryPairedDeviceStore()
        let serverPin = try DeviceIdentity.ephemeral(name: "server").pin
        let pairing = PairingCoordinator(serverName: "mini", serverPin: serverPin, devices: devices)
        let api = BelfryServer(configuration: .init(info: ServerInfo(name: "mini", serverVersion: "0", keyHash: serverPin.hex)),
                               provider: provider, devices: devices, pairing: pairing)
        let server = try await LocalSocketServer.start(provider: provider, api: api)
        let admin = UnixSocketLocalTierClient(socketPath: server.path, client: BelfryLocalAdmin.client)
        let agentClient = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")

        // This test process stands in for an agent, which creates a shell through the local tier.
        let agent = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], purpose: .agent), for: .local("kolo"))
        await provider.setPID(agent.id, getppid())
        let shell = try await agentClient.create(LocalCreateRequest(arguments: ["zsh"], purpose: .interactive))
        try await provider.terminate(agent.id, by: .local("kolo"))

        // Then stands in for `belfry pair` typed into that shell.
        await provider.setPID(shell.terminal.id, getppid())
        do {
            _ = try await admin.openPairing(seconds: 30)
            Issue.record("a shell an agent created opened pairing")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("inside agent terminal \(shell.terminal.id)"))
        }
        #expect(await pairing.isOpen == false)

        // A shell created with no agent around is a person's.
        try await provider.terminate(shell.terminal.id, by: .local("kolo"))
        let person = try await agentClient.create(LocalCreateRequest(arguments: ["zsh"], purpose: .interactive))
        await provider.setPID(person.terminal.id, getppid())
        #expect(try await admin.openPairing(seconds: 30).open)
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
#endif
