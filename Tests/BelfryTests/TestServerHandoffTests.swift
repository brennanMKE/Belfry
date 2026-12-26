// TestServerHandoffTests.swift

#if canImport(BelfryRemoteCLI)
import BelfryClient
import BelfryRemoteCLI
#endif
import BelfryCLIKit
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

/// Issue 0238: a test server carries its in-memory key (and only a test server carries one) across
/// a hand-off, and `--resume` takes its terminals back after a failed image.
@Suite struct TestServerHandoffKeyTests {
    func plist<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    @Test func aTestServersStateCarriesItsKeyAndPort() async throws {
        let sandbox = try TestServerTests.Sandbox()
        defer { sandbox.remove() }
        let running = try await TestServerTests.Running.start(try sandbox.make())
        let carried = try #require(await running.server.host.testServerHandoff())
        #expect(carried.key == running.server.keyStore.handoffKey)
        #expect(carried.apiPort == running.ready.port)
        #expect(carried.home == running.ready.home && carried.instance == running.ready.instance)
        #expect(carried.pairingCodes == running.ready.pairingCodes)
        #expect(running.ready.capabilities == [ServerCapability.testServerHandoff, ServerCapability.testServerRestart])
        #expect(running.ready.handoffs == 0 && running.ready.takeBacks == 0 && running.ready.lastHandoff == nil)
        try await running.shutdown()
    }

    /// A normal host has no key to give: not with its file key, not even when it is told it is a
    /// test server, and not with an in-memory key unless it is one.
    @Test func aNormalHostNeverPutsAKeyInTheState() async throws {
        try await RunningHost.with { running in
            #expect(running.ready.apiPort != nil)
            #expect(await running.host.testServerHandoff() == nil)
        }
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        var told = RunningHost.configuration(folder: folder)
        told.testServer = TestServerSettings(pairingCodes: ["1234"], permissions: .standard)
        let running = try await RunningHost.start(told, folder: folder)
        #expect(running.ready.apiPort != nil)
        #expect(await running.host.testServerHandoff() == nil)
        try await running.shutdown()

        let memoryFolder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: memoryFolder) }
        var memory = RunningHost.configuration(folder: memoryFolder)
        memory.api?.keyStore = InMemoryDeviceKeyStore()
        let inMemory = try await RunningHost.start(memory, folder: memoryFolder)
        #expect(await inMemory.host.testServerHandoff() == nil)
        try await inMemory.shutdown()
    }

    /// A normal host given a state with a test server's key refuses the state (and with it the key),
    /// adopting only the header's terminals; a test server reads it.
    @Test func aNormalHostRefusesAStateWithAKey() async throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let configuration = RunningHost.configuration(folder: folder)
        let host = try BelfryHost(configuration: configuration)
        let state = HostHandoffState(variant: configuration.variant.rawValue, hostPID: getpid(), writtenAt: Date(), handoffs: 7,
                                     shell: ShellProvider.HandoffState(exits: 0, terminals: []), webSessions: [:],
                                     instanceID: configuration.instanceID, instance: configuration.instance, takeBacks: 3,
                                     testServer: TestServerHandoff(key: InMemoryDeviceKeyStore().handoffKey, home: folder,
                                                                   instance: configuration.instance, apiPort: 1, pairingCodes: ["1234"],
                                                                   permissions: DevicePermissions.standard.rawValue))
        let payload = try plist(state)
        _ = await host.adopt(.state(payload, orphans: []))
        #expect(host.handoffs.count.withLock { $0 } == 1)
        #expect(host.handoffs.takeBacks.withLock { $0 } == 0)

        var withoutKey = state
        withoutKey.testServer = nil
        let other = try BelfryHost(configuration: configuration)
        _ = await other.adopt(.state(try plist(withoutKey), orphans: []))
        #expect(other.handoffs.count.withLock { $0 } == 7)
        #expect(other.handoffs.takeBacks.withLock { $0 } == 3)
        #expect(other.handoffs.last.withLock { $0 }?.outcome == HandoffOutcome.handedOff)
    }

    /// What the next image does with the state: the same key, port, home and pairings; then the
    /// device paired before still reaches it with its pin.
    @Test func aContinuedTestServerKeepsItsKeyPortAndPairings() async throws {
        let sandbox = try TestServerTests.Sandbox()
        defer { sandbox.remove() }
        let first = try await TestServerTests.Running.start(try sandbox.make())
        let home = URL(fileURLWithPath: first.ready.home)
        defer { try? FileManager.default.removeItem(at: home) }
        #if canImport(BelfryRemoteCLI)
        let client = try await TestServerTests.pairClient(first, in: sandbox)
        #endif
        let carried = try #require(await first.server.host.testServerHandoff())
        first.stop.yield()
        first.stop.finish()
        try await first.task.value
        await first.server.endTerminals()

        var state = HostHandoffState(variant: "beta", hostPID: getpid(), writtenAt: Date(), handoffs: 1,
                                     shell: ShellProvider.HandoffState(exits: 0, terminals: []), webSessions: [:],
                                     instanceID: first.server.host.configuration.instanceID, instance: first.ready.instance,
                                     testServer: carried)
        let other = try TestServerTests.Sandbox()
        defer { other.remove() }
        #expect(throws: TestServerError.self) {
            try TestServer(continuing: .state(try plist(state), orphans: []), hostPID: getpid(),
                           resuming: other.root, variant: .beta, registry: sandbox.registry)
        }
        #expect(throws: TestServerError.self) {
            try TestServer(continuing: .state(try plist(state), orphans: []), hostPID: getpid() + 1,
                           resuming: nil, variant: .beta, registry: sandbox.registry)
        }
        state.testServer = nil
        #expect(throws: TestServerError.self) {
            try TestServer(continuing: .state(try plist(state), orphans: []), hostPID: getpid(),
                           resuming: nil, variant: .beta, registry: sandbox.registry)
        }
        state.testServer = carried

        let next = try TestServer(continuing: .state(try plist(state), orphans: []), hostPID: getpid(), resuming: nil,
                                  variant: .beta, registry: sandbox.registry,
                                  shell: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin"],
                                               homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
        _ = await next.host.adopt(.state(try plist(state), orphans: []))
        let second = try await TestServerTests.Running.start(next)
        #expect(second.ready.pin == first.ready.pin)
        #expect(second.ready.port == first.ready.port)
        #expect(second.ready.home == first.ready.home && second.ready.instance == first.ready.instance)
        #expect(second.ready.pairingCodes == first.ready.pairingCodes)
        #expect(second.ready.handoffs == 1 && second.ready.lastHandoff?.outcome == HandoffOutcome.handedOff)
        #expect(second.server.host.configuration.instanceID == first.server.host.configuration.instanceID)
        #if canImport(BelfryRemoteCLI)
        #expect(second.server.host.devices?.all().map(\.name) == ["ci-runner"])
        #expect(await second.server.host.pairing?.isOpen == false)
        #expect(try await client.terminals().isEmpty)
        #endif
        try await second.shutdown()
    }

    @Test func resumeTakesOnlyATestServersHome() throws {
        let sandbox = try TestServerTests.Sandbox()
        defer { sandbox.remove() }
        let fine = sandbox.root.appendingPathComponent("belfry-test-abc123")
        try FileManager.default.createDirectory(at: fine, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try TestServer.checkResumable(fine, registry: sandbox.registry)

        let named = sandbox.root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: named, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(throws: TestServerError.self) { try TestServer.checkResumable(named, registry: sandbox.registry) }

        let open = sandbox.root.appendingPathComponent("belfry-test-open12")
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        #expect(throws: TestServerError.self) { try TestServer.checkResumable(open, registry: sandbox.registry) }

        for protected in [sandbox.registry.root.appendingPathComponent("belfry-test-abc123"),
                          sandbox.registry.builtInDataFolder(BelfryInstance.beta).appendingPathComponent("belfry-test-abc123"),
                          sandbox.registry.builtInDataFolder(BelfryInstance.prod).appendingPathComponent("belfry-test-abc123")] {
            try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            #expect(throws: TestServerError.self) { try TestServer.checkResumable(protected, registry: sandbox.registry) }
        }
    }

    @Test func parsesTheHandoffFlags() throws {
        #expect(try TestServerOptions.parse(["--fail-next-handoff", "crash"]).failNextHandoff == "crash-in-adopt")
        #expect(try TestServerOptions.parse(["--fail-next-handoff", "exit"]).failNextHandoff == "exit-before-serving")
        #expect(try TestServerOptions.parse(["--fail-next-handoff", "hang"]).failNextHandoff == "hang-before-serving")
        #expect(throws: HostOptions.ParseError.badValue("--fail-next-handoff", "later")) {
            try TestServerOptions.parse(["--fail-next-handoff", "later"])
        }
        let resumed = try TestServerOptions.parse(["--json", "--resume", "/tmp/belfry-test-abc123", "--exit-with-stdin"])
        #expect(resumed.resume?.path == "/tmp/belfry-test-abc123" && resumed.json && resumed.exitsWithStdin)
        for flag in [["--instance", "test-x"], ["--temp-dir", "/tmp"], ["--devices", "2"], ["--permissions", "none"],
                     ["--pairing-seconds", "60"]] {
            #expect(throws: HostOptions.ParseError.self) { try TestServerOptions.parse(["--resume", "/tmp/belfry-test-abc123"] + flag) }
        }
        let exec = try TestServerOptions.parse(["--json", "--devices", "2", "--resume", "/tmp/belfry-test-abc123",
                                                Handoff.adoptFlag, "7", Handoff.keeperFlag, "8:4242"])
        #expect(exec.adoptFD == 7 && exec.handoffKeeper == HandoffKeeper(channel: 8, pid: 4242))
    }
}

/// A real `belfry-host-beta test-server --json` process: its ready lines (JSON, on stdout) and
/// everything else it and its keeper print.
final class TestServerProcess: @unchecked Sendable {
    let process = Process()
    let lines = HostUnderTest.Lines()
    private let exit = ExitSignal()
    var pid: Int32 { process.processIdentifier }

    init(_ arguments: [String]) throws {
        guard FileManager.default.isExecutableFile(atPath: HostUnderTest.host) else { throw HostUnderTestError.notBuilt }
        process.executableURL = URL(fileURLWithPath: HostUnderTest.host)
        process.arguments = ["test-server", "--json"] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        let exit = self.exit
        process.terminationHandler = { _ in exit.fire() }
        try process.run()
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let splitter = LineSplitter()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                continuation.finish()
                return
            }
            splitter.feed(data).forEach { continuation.yield($0) }
        }
        let lines = self.lines
        Task.detached {
            for await line in stream { await lines.append(line) }
        }
    }

    static func isReady(_ line: String) -> Bool { line.hasPrefix("{\"") }

    /// The `count`th ready line.
    func ready(_ count: Int) async throws -> TestServerReady {
        try await lines.wait("ready line \(count)") { $0.count(where: Self.isReady) >= count }
        let line = try #require(await lines.text.components(separatedBy: "\n").filter(Self.isReady).dropFirst(count - 1).first)
        return try BelfryJSON.decoder().decode(TestServerReady.self, from: Data(line.utf8))
    }

    func exited() async throws {
        let exit = self.exit
        try await withHangGuard(HostUnderTest.guardLimit, "the test server's exit") { await exit.wait() }
    }

    /// SIGTERM (it ends its terminals and deletes its home), then SIGKILL past the guard.
    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        if !exit.wait(for: HostUnderTest.guardLimit) {
            kill(pid, SIGKILL)
            _ = exit.wait(for: HostUnderTest.guardLimit)
        }
    }
}

/// Issue 0238 end to end, with the real `belfry-host-beta`: a paired client's terminals come back
/// after a test server's hand-off, good or failed.
@Suite(.timeLimit(.minutes(3)), .serialized)
struct TestServerHandoffTests {
    #if canImport(BelfryRemoteCLI)
    struct Client {
        let folder: URL
        let client: BelfryClient

        /// Pairs a client store in a folder of the test's own, as Batty's loop does.
        static func pair(_ ready: TestServerReady) async throws -> Client {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bthc-\(UUID().uuidString.prefix(8))")
            let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": folder.path], variant: .beta,
                                     localHostName: { "ci-runner" }, remote: RemoteRunner())
            let paired = await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", ready.pairingCode, "--key-pin", ready.pin],
                                             context: context)
            #expect(paired.exitCode == .ok, "\(paired.stderr)")
            let identity = try BelfryClientStore(folder: folder).identity(name: "ci-runner")
            return Client(folder: folder, client: BelfryClient(baseURL: try #require(URL(string: ready.url)), serverPin: KeyPin(hex: ready.pin),
                                                               identity: identity))
        }
    }

    /// Two terminals, one from the paired device and one from the local tier.
    func makeTerminals(_ ready: TestServerReady, _ client: Client) async throws -> (all: [TerminalInfo], device: String) {
        let created = try await client.client.create(CreateTerminalRequest(command: "/bin/cat"))
        _ = try await UnixSocketLocalTierClient(socketPath: ready.socket, client: "tests")
            .create(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x"]))
        let terminals = try await all(ready)
        #expect(terminals.count == 2 && terminals.allSatisfy { $0.state == .running && $0.pid != nil })
        return (terminals, created.terminal.id)
    }

    func all(_ ready: TestServerReady) async throws -> [TerminalInfo] {
        try await UnixSocketLocalTierClient(socketPath: ready.socket, client: "tests").terminals(labels: [:]).sorted { $0.id < $1.id }
    }

    @Test func aHandedOffTestServerKeepsItsKeyPairingsAndTerminals() async throws {
        let server = try TestServerProcess([])
        defer { server.stop() }
        let first = try await server.ready(1)
        defer { try? FileManager.default.removeItem(atPath: first.home) }
        #expect(first.capabilities == [ServerCapability.testServerHandoff, ServerCapability.testServerRestart] && first.handoffs == 0 && first.takeBacks == 0)
        let client = try await Client.pair(first)
        defer { try? FileManager.default.removeItem(at: client.folder) }
        let (before, device) = try await makeTerminals(first, client)

        let admin = UnixSocketLocalTierClient(socketPath: first.socket, client: BelfryLocalAdmin.client)
        _ = try await admin.handoff(LocalHandoffRequest())
        let second = try await server.ready(2)
        #expect(second.pid == first.pid && second.pid == server.pid)
        #expect(second.pin == first.pin && second.port == first.port && second.home == first.home && second.instance == first.instance)
        #expect(second.handoffs == 1 && second.takeBacks == 0)
        #expect(second.lastHandoff?.outcome == HandoffOutcome.handedOff && second.lastHandoff?.running == 2)

        let after = try await all(first)
        #expect(after.map(\.id) == before.map(\.id) && after.map(\.pid) == before.map(\.pid))
        #expect(after.allSatisfy { $0.state == .running })
        #expect(try await client.client.terminals().map(\.id) == [device])
        let status = try await UnixSocketLocalTierClient(socketPath: first.socket, client: "tests").serverStatus()
        #expect(status.handoffs == 1 && status.takeBacks == 0 && status.lastHandoff?.outcome == HandoffOutcome.handedOff)
        #expect(status.devices?.map(\.name) == ["ci-runner"])

        server.stop()
        #expect(server.process.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: first.home))
    }

    /// `--fail-next-handoff`: the image after the hand-off fails; the shells stay with the keeper;
    /// `--resume <home>` takes them back with the same key, port and pairings.
    @Test(arguments: ["crash", "exit", "hang"])
    func aFailedImageIsTakenBackByResume(failure: String) async throws {
        let cleanup = KeeperCleanup()
        defer { cleanup.run() }
        let server = try TestServerProcess(["--fail-next-handoff", failure])
        defer { server.stop() }
        let first = try await server.ready(1)
        defer { try? FileManager.default.removeItem(atPath: first.home) }
        let client = try await Client.pair(first)
        defer { try? FileManager.default.removeItem(at: client.folder) }
        let (before, device) = try await makeTerminals(first, client)
        let shells = before.compactMap(\.pid)

        let admin = UnixSocketLocalTierClient(socketPath: first.socket, client: BelfryLocalAdmin.client)
        _ = try await admin.handoff(LocalHandoffRequest())
        let mode = try #require(TestServerOptions.handoffFailures[failure])
        try await server.lines.wait("the failure") { $0.contains { $0.contains("\(BelfryHostMain.testFailureVariable)=\(mode)") } }
        if failure == "hang" {
            #expect(server.process.isRunning)
            #expect(kill(server.pid, SIGKILL) == 0)
        }
        try await server.exited()
        switch failure {
        case "exit": #expect(server.process.terminationReason == .exit && server.process.terminationStatus == 1)
        default: #expect(server.process.terminationReason == .uncaughtSignal && server.process.terminationStatus == SIGKILL)
        }
        try await server.lines.wait("the keeper holding") { $0.contains { $0.contains("terminals at") } }
        let keeper = try #require(number(after: "belfry-host hand-off keeper ", in: await server.lines.text))
        cleanup.add(keeper)
        #expect(isAlive(keeper) && shells.allSatisfy(isAlive))
        #expect(FileManager.default.fileExists(atPath: first.home))

        let resumed = try TestServerProcess(["--resume", first.home])
        defer { resumed.stop() }
        let back = try await resumed.ready(1)
        #expect(back.pid == resumed.pid && back.pid != first.pid)
        #expect(back.pin == first.pin && back.port == first.port && back.home == first.home && back.instance == first.instance)
        #expect(back.takeBacks == 1 && back.handoffs == 0)
        #expect(back.lastHandoff?.outcome == HandoffOutcome.takenBack && back.lastHandoff?.running == 2)
        try await awaitExit(of: keeper, "the keeper's exit")

        let after = try await all(first)
        #expect(after.map(\.id) == before.map(\.id) && after.map(\.pid) == before.map(\.pid))
        #expect(after.allSatisfy { $0.state == .running })
        #expect(try await client.client.terminals().map(\.id) == [device])
        let status = try await UnixSocketLocalTierClient(socketPath: back.socket, client: "tests").serverStatus()
        #expect(status.takeBacks == 1 && status.lastHandoff?.outcome == HandoffOutcome.takenBack)
        #expect(status.devices?.map(\.name) == ["ci-runner"])

        // The flag failed one hand-off only: the resumed server hands off as usual.
        _ = try await UnixSocketLocalTierClient(socketPath: back.socket, client: BelfryLocalAdmin.client).handoff(LocalHandoffRequest())
        let again = try await resumed.ready(2)
        #expect(again.pid == back.pid && again.handoffs == 1 && again.takeBacks == 1 && again.pin == first.pin)
        #expect(try await all(back).map(\.id) == before.map(\.id))
        #expect(try await client.client.terminals().map(\.id) == [device])

        resumed.stop()
        #expect(resumed.process.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: first.home))
        for shell in shells { try await awaitExit(of: shell, "shell \(shell)'s exit") }
    }
    #endif

    /// Nothing to take back: `--resume` refuses and leaves the home alone.
    @Test func resumeWithoutAKeeperRefuses() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-test-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: home.appendingPathComponent("run"), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let server = try TestServerProcess(["--resume", home.path])
        defer { server.stop() }
        try await server.exited()
        #expect(server.process.terminationStatus == 2)
        #expect(await server.lines.text.contains("no hand-off keeper holds terminals"))
        #expect(FileManager.default.fileExists(atPath: home.path))
    }
}
