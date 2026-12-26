// TestServerTests.swift

#if canImport(BelfryRemoteCLI)
import BelfryClient
import BelfryRemoteCLI
#endif
import BelfryCLIKit
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
import Foundation
import Testing

/// `belfry-host test-server` (issue 0215), in-process: a registry and home of the test's own, so
/// nothing reads or writes the user's Belfry folders.
@Suite struct TestServerTests {
    struct Sandbox {
        let root: URL
        let registry: BelfryInstanceRegistry

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bts-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
            registry = BelfryInstanceRegistry(root: root.appendingPathComponent("instances"), home: root.appendingPathComponent("home"),
                                              layout: .macOS)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        /// Homes go in the temporary folder itself: one level deeper, the socket path is past 104 bytes.
        var options: TestServerOptions { TestServerOptions() }

        func make(_ options: TestServerOptions? = nil) throws -> TestServer {
            try TestServer(options: options ?? self.options, variant: .beta, registry: registry,
                           shell: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                        homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
        }
    }

    /// A started server and what stops it.
    struct Running {
        let server: TestServer
        let ready: TestServerReady
        let stop: AsyncStream<Void>.Continuation
        let task: Task<Void, any Error>

        static func start(_ server: TestServer) async throws -> Running {
            let (events, readyContinuation) = AsyncStream<TestServerReady>.makeStream()
            let (stopped, stop) = AsyncStream<Void>.makeStream()
            let task = Task {
                defer { readyContinuation.finish() }
                try await server.run(onEvent: { event in
                    if case .ready(let ready) = event { readyContinuation.yield(ready) }
                }, until: {
                    for await _ in stopped { return }
                })
            }
            var iterator = events.makeAsyncIterator()
            guard let ready = await iterator.next() else {
                try await task.value
                throw LoopbackError.notListening
            }
            return Running(server: server, ready: ready, stop: stop, task: task)
        }

        /// What `TestServerMain` does on SIGTERM.
        func shutdown() async throws {
            stop.yield()
            stop.finish()
            try await task.value
            await server.endTerminals()
            try server.removeHome()
        }
    }

    @Test func readyLineNamesAReachableServer() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let running = try await Running.start(try sandbox.make())
        let ready = running.ready
        #expect(ready.port > 0)
        #expect(ready.address == "127.0.0.1:\(ready.port)")
        #expect(ready.url == "https://127.0.0.1:\(ready.port)")
        #expect(ready.pin == running.server.host.identity?.pin.hex)
        #expect(ready.pin.count == 64)
        #expect(ready.instance.hasPrefix("test-") && ready.instance.count == 13)
        #expect(ready.pairingCode.count == 4 && ready.pairingCode.allSatisfy(\.isNumber))
        #expect(ready.pairingCode == running.server.pairingCode)
        #expect(ready.pairingExpiresAt != nil)
        #expect(ready.pid == getpid())
        #expect(ready.variant == "beta")
        #expect(ready.home.hasPrefix(TestServer.canonical(NSTemporaryDirectory()) + "/belfry-test-"))
        #expect(ready.socket == ready.home + "/run/belfry.sock")
        #expect(running.server.host.web == nil)
        #expect(running.server.host.configuration.api?.advertise == false)
        #expect(running.server.host.configuration.api?.host == "127.0.0.1")
        #expect(running.server.host.configuration.registry == nil)
        #expect(await running.server.host.pairing?.isOpen == true)

        let line = try ready.jsonLine()
        #expect(line.last == UInt8(ascii: "\n") && line.dropLast().allSatisfy { $0 != UInt8(ascii: "\n") })
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(Set(object.keys) == ["address", "url", "port", "pin", "socket", "pid", "instance", "home", "pairingCode",
                                     "pairingCodes", "pairingExpiresAt", "variant", "version", "permissions", "handoffs", "takeBacks",
                                     "capabilities", "restarts", "lastStart", "keepsHome"])
        #expect(ready.permissions == ["controlOwn", "observeOthers", "logs"])
        #expect(ready.pairingCodes == [ready.pairingCode])
        #expect(object["pairingCodes"] as? [String] == [ready.pairingCode])
        #expect(object["pairingCode"] as? String == ready.pairingCode)
        #expect(String(decoding: line, as: UTF8.self).contains("\"socket\":\"\(ready.socket)\""))

        let status = try await UnixSocketLocalTierClient(socketPath: ready.socket, client: "tests").serverStatus()
        #expect(status.instance == ready.instance)
        #expect(status.ports.api == ready.port)
        #expect(status.pairing?.open == true)
        try await running.shutdown()
    }

    /// The key is made in memory and never written: no `device.key`, no Keychain or Secure Enclave
    /// store is ever asked for it.
    @Test func keyIsSoftwareAndOnlyInMemory() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let running = try await Running.start(try sandbox.make())
        let server = running.server
        #expect(server.host.configuration.api?.keyStore is InMemoryDeviceKeyStore)
        #expect(server.host.keyProtection == .software)
        let key = try server.keyStore.loadOrCreate()
        #expect(key.protection == .software)
        #expect(try DeviceIdentity(key: key, name: "x").pin == server.host.identity?.pin)
        #expect(!FileManager.default.fileExists(atPath: server.home.appendingPathComponent("device.key").path))
        let files = try FileManager.default.subpathsOfDirectory(atPath: server.home.path)
        #expect(!files.contains { $0.hasSuffix(".key") })
        try await running.shutdown()
    }

    @Test func stoppingEndsTerminalsAndDeletesTheHome() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let running = try await Running.start(try sandbox.make())
        let home = running.server.home
        let local = UnixSocketLocalTierClient(socketPath: running.ready.socket, client: "tests")
        let created = try await local.create(LocalCreateRequest(arguments: ["/bin/sleep", "600"]))
        #expect(created.terminal.state == .running)
        #expect(FileManager.default.fileExists(atPath: home.path))
        let provider = running.server.host.provider
        try await running.shutdown()
        #expect(!FileManager.default.fileExists(atPath: home.path))
        #expect(await provider.terminals().allSatisfy { $0.state != .running })
    }

    @Test func refusesAHomeInBelfrysData() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let registry = sandbox.registry
        let support = sandbox.root.appendingPathComponent("home/Library/Application Support")
        let configured = registry.defaultDataFolder("delta")
        try FileManager.default.createDirectory(at: registry.folder("delta"), withIntermediateDirectories: true)
        try Data(#"{"tag":"delta","ports":{"tailnet":7660,"web":7661,"api":7662}}"#.utf8).write(to: registry.configURL("delta"))
        for folder in [registry.builtInDataFolder(BelfryInstance.prod), registry.builtInDataFolder(BelfryInstance.beta),
                       support.appendingPathComponent("co.sstools.Belfry/sub"), support.appendingPathComponent("Belfry"),
                       registry.root, registry.root.appendingPathComponent("alpha/data/deeper"), configured] {
            var options = sandbox.options
            options.tempFolder = folder
            do {
                _ = try sandbox.make(options)
                Issue.record("\(folder.path) was taken")
            } catch let error as TestServerError {
                guard case .protectedFolder = error else { Issue.record("\(folder.path): \(error)"); continue }
            }
        }
        // Nothing was made in any of them.
        #expect(!FileManager.default.fileExists(atPath: registry.builtInDataFolder(BelfryInstance.prod).path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: registry.root.path) == ["delta"])
    }

    @Test func refusesATakenOrForeignInstanceName() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let registry = sandbox.registry
        try FileManager.default.createDirectory(at: registry.folder("test-taken"), withIntermediateDirectories: true)
        try Data(#"{"tag":"test-taken","ports":{"tailnet":7660,"web":7661,"api":7662}}"#.utf8).write(to: registry.configURL("test-taken"))
        try FileManager.default.createDirectory(at: registry.folder("test-leftover"), withIntermediateDirectories: true)
        let cases: [(String, TestServerError)] = [
            ("prod", .badInstance("prod")), ("beta", .badInstance("beta")), ("alpha", .badInstance("alpha")),
            ("gamma", .badInstance("gamma")), ("test-", .badInstance("test-")), ("Test-x", .badInstance("Test-x")),
            ("test-taken", .instanceTaken("test-taken")), ("test-leftover", .instanceTaken("test-leftover")),
        ]
        for (tag, expected) in cases {
            var options = sandbox.options
            options.instance = tag
            #expect(throws: expected) { try sandbox.make(options) }
        }
    }

    @Test func parsesItsFlags() throws {
        let options = try TestServerOptions.parse(["--json", "--instance", "test-ci", "--temp-dir", "/tmp", "--pairing-seconds", "60",
                                                   "--exit-with-stdin"])
        #expect(options.json && options.exitsWithStdin)
        #expect(options.instance == "test-ci")
        #expect(options.tempFolder?.path == "/tmp")
        #expect(options.pairingWindow == .seconds(60))
        #expect(TestServerOptions().pairingWindow == .seconds(300))
        #expect(throws: HostOptions.ParseError.badValue("--pairing-seconds", "0")) { try TestServerOptions.parse(["--pairing-seconds", "0"]) }
        #expect(throws: HostOptions.ParseError.unknown("--data")) { try TestServerOptions.parse(["--data", "/x"]) }
        #expect(throws: HostOptions.ParseError.help) { try TestServerOptions.parse(["--help"]) }
        #expect(options.permissions == nil)
        #expect(options.devices == 1)
    }

    @Test func parsesDevices() throws {
        #expect(try TestServerOptions.parse(["--devices", "2"]).devices == 2)
        #expect(try TestServerOptions.parse(["--devices", "1"]).devices == 1)
        #expect(try TestServerOptions.parse(["--devices", "8"]).devices == 8)
        for bad in ["0", "9", "-1", "two", ""] {
            #expect(throws: HostOptions.ParseError.badValue("--devices", bad)) { try TestServerOptions.parse(["--devices", bad]) }
        }
        #expect(throws: HostOptions.ParseError.missingValue("--devices")) { try TestServerOptions.parse(["--devices"]) }
        #expect(TestServerOptions.usage(.beta).contains("--devices N"))
    }

    @Test func makesOneDistinctCodePerDevice() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var options = sandbox.options
        options.devices = 8
        let server = try sandbox.make(options)
        defer { try? server.removeHome() }
        #expect(server.pairingCodes.count == 8)
        #expect(Set(server.pairingCodes).count == 8)
        #expect(server.pairingCodes[0] == server.pairingCode)
        #expect(server.pairingCodes.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isNumber) })
        let text = TestServerMain.readyText(
            TestServerReady(address: "127.0.0.1:1", url: "https://127.0.0.1:1", port: 1, pin: "p", socket: "s", pid: 1, instance: "test-x",
                            home: "h", pairingCode: "1111", pairingCodes: ["1111", "2222"], pairingExpiresAt: nil, variant: "beta",
                            version: "0", permissions: nil),
            cli: "belfry-beta")
        #expect(text.contains("  pairing codes 1111 2222 (one device each, in this order)\n  permissions"))
    }

    @Test func parsesPermissions() throws {
        #expect(try TestServerOptions.parse(["--permissions", "controlOwn,observeLocal"]).permissions == [.controlOwn, .observeLocal])
        #expect(try TestServerOptions.parse(["--permissions", " observeOthers , logs,"]).permissions == [.observeOthers, .logs])
        #expect(try TestServerOptions.parse(["--permissions", "mcp,controlOthers"]).permissions == [.mcp, .controlOthers])
        #expect(try TestServerOptions.parse(["--permissions", "none"]).permissions == [])
        #expect(try TestServerOptions.parse(["--permissions", ""]).permissions == [])
        #expect(throws: HostOptions.ParseError.unknownPermission("observeAll")) {
            try TestServerOptions.parse(["--permissions", "controlOwn,observeAll"])
        }
        #expect(throws: HostOptions.ParseError.unknownPermission("none")) { try TestServerOptions.parse(["--permissions", "none,logs"]) }
        #expect(throws: HostOptions.ParseError.missingValue("--permissions")) { try TestServerOptions.parse(["--permissions"]) }
        #expect(HostOptions.ParseError.unknownPermission("observeAll").description
                    == "unknown permission observeAll in --permissions; one of controlOwn, observeOthers, observeLocal, mcp, logs, controlOthers or none")
        let usage = TestServerOptions.usage(.beta)
        #expect(usage.contains("--permissions LIST") && usage.contains("default controlOwn,observeOthers,logs"))
    }

    @Test func theCLIBecomesTheHostBesideIt() async throws {
        let calls = CallLog()
        let context = CLIContext(environment: [:], variant: .beta, hostExecutable: "/opt/belfry/belfry-host-beta",
                                 exec: { executable, arguments in
                                     calls.append(executable, arguments)
                                     return ENOENT
                                 })
        let result = await BelfryCLI.run(["test-server", "--json", "--pairing-seconds", "60", "--permissions", "observeOthers"],
                                         context: context)
        #expect(calls.all == [["/opt/belfry/belfry-host-beta", "test-server", "--json", "--pairing-seconds", "60", "--permissions",
                               "observeOthers"]])
        #expect(result.exitCode == .failed)
        #expect(result.stderr.contains("can't run /opt/belfry/belfry-host-beta"))

        let help = await BelfryCLI.run(["test-server", "--help"], context: context)
        #expect(help.exitCode == .ok && help.stdout.contains("usage: belfry-beta test-server"))
        #expect(help.stdout.contains("--permissions"))
        #expect(calls.all.count == 1)
        let missing = await BelfryCLI.run(["test-server"], context: CLIContext(environment: [:], variant: .beta))
        #expect(missing.exitCode == .failed && missing.stderr.contains("no belfry-host-beta beside this belfry-beta"))
        let leading = await BelfryCLI.run(["--instance", "beta", "test-server"], context: context)
        #expect(leading.exitCode == .usage)
        #expect(calls.all.count == 1)
    }

    final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        func append(_ executable: String, _ arguments: [String]) { lock.withLock { calls.append([executable] + arguments) } }
        var all: [[String]] { lock.withLock { calls } }
    }

    #if canImport(BelfryRemoteCLI)
    /// What Batty's tests do: pair a throwaway client store with the printed code, no person and
    /// no window, then reach the server over mutual TLS.
    @Test func aClientPairsWithThePrintedCodeAndListsTerminals() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let running = try await Running.start(try sandbox.make())
        let ready = running.ready
        let clientHome = sandbox.root.appendingPathComponent("client")
        let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": clientHome.path], variant: .beta,
                                 localHostName: { "ci-runner" }, remote: RemoteRunner())

        let wrongKey = String(repeating: "0", count: 64)
        let refused = await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", ready.pairingCode, "--key-pin", wrongKey],
                                          context: context)
        #expect(refused.exitCode == .failed)
        #expect(refused.stderr.contains("not the --key-pin given; not paired"))
        #expect(try BelfryClientStore(folder: clientHome).hosts().hosts.isEmpty)

        let paired = await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", ready.pairingCode, "--key-pin", ready.pin, "--json"],
                                         context: context)
        #expect(paired.exitCode == .ok, "\(paired.stderr)")
        let host = try BelfryJSON.decoder().decode(PairedHost.self, from: Data(paired.stdout.utf8))
        #expect(host.name == ready.instance)
        #expect(host.keyHash == ready.pin)
        #expect(running.server.host.devices?.all().map(\.name) == ["ci-runner"])
        #expect(running.server.host.devices?.all().map(\.permissions) == [.standard])
        #expect(await running.server.host.pairing?.isOpen == false)

        let identity = try BelfryClientStore(folder: clientHome).identity(name: "ci-runner")
        let client = BelfryClient(baseURL: try #require(URL(string: ready.url)), serverPin: KeyPin(hex: ready.pin), identity: identity)
        let created = try await client.create(CreateTerminalRequest(command: "/bin/sleep 600"))

        let listed = await BelfryCLI.run(["list", "--host", ready.instance, "--json"], context: context)
        #expect(listed.exitCode == .ok, "\(listed.stderr)")
        let terminals = try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(listed.stdout.utf8))
        #expect(terminals.map(\.id) == [created.terminal.id])

        let again = await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", ready.pairingCode], context: context)
        #expect(again.exitCode == .failed)
        try await running.shutdown()
        #expect(!FileManager.default.fileExists(atPath: ready.home))
    }

    /// `hosts pair --pin code` from a client store (so a key) of its own, `client-<name>`.
    static func pair(_ running: Running, in sandbox: Sandbox, code: String, name: String = "ci-runner") async -> CLIOutput {
        let ready = running.ready
        let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": sandbox.root.appendingPathComponent("client-\(name)").path],
                                 variant: .beta, localHostName: { name }, remote: RemoteRunner())
        return await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", code, "--key-pin", ready.pin], context: context)
    }

    /// Pairs a client store of the test's own with `running`'s code, as `hosts pair --pin` does.
    static func pairClient(_ running: Running, in sandbox: Sandbox, code: String? = nil, name: String = "ci-runner") async throws
        -> BelfryClient {
        let ready = running.ready
        let paired = await pair(running, in: sandbox, code: code ?? ready.pairingCode, name: name)
        #expect(paired.exitCode == .ok, "\(paired.stderr)")
        let identity = try BelfryClientStore(folder: sandbox.root.appendingPathComponent("client-\(name)")).identity(name: name)
        return BelfryClient(baseURL: try #require(URL(string: ready.url)), serverPin: KeyPin(hex: ready.pin), identity: identity)
    }

    /// `--devices 2` (issue 0219): two clients with keys of their own pair with the two codes, in
    /// order, both with `--permissions`; a used code pairs nothing more; then, as Batty's loop
    /// checks, the controlOwn-only device B can't reach the terminal device A made.
    @Test func twoDevicesPairWithTheirOwnCodes() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var options = sandbox.options
        options.devices = 2
        options.permissions = [.controlOwn]
        let running = try await Running.start(try sandbox.make(options))
        let ready = running.ready
        let codes = try #require(ready.pairingCodes)
        #expect(codes.count == 2 && codes[0] == ready.pairingCode && codes[0] != codes[1])
        let object = try #require(try JSONSerialization.jsonObject(with: try ready.jsonLine()) as? [String: Any])
        #expect(object["pairingCodes"] as? [String] == codes)

        let a = try await Self.pairClient(running, in: sandbox, code: codes[0], name: "mac-a")
        #expect(await running.server.host.pairing?.isOpen == true)
        // codes[0] is used: another key trying it is a wrong PIN (the next pairing is codes[1]'s).
        let reused = await Self.pair(running, in: sandbox, code: codes[0], name: "mac-c")
        #expect(reused.exitCode == .failed && reused.stderr.contains("wrong PIN; not paired"), "\(reused.stderr)")
        #expect(await running.server.host.pairing?.isOpen == true)

        let b = try await Self.pairClient(running, in: sandbox, code: codes[1], name: "mac-b")
        #expect(await running.server.host.pairing?.isOpen == false)
        let devices = try #require(running.server.host.devices?.all())
        #expect(devices.map(\.name).sorted() == ["mac-a", "mac-b"])
        #expect(Set(devices.map(\.pin)).count == 2)
        #expect(devices.allSatisfy { $0.permissions == [.controlOwn] })
        let again = await Self.pair(running, in: sandbox, code: codes[1], name: "mac-d")
        #expect(again.exitCode == .failed)
        #expect(running.server.host.devices?.all().count == 2)

        let made = try await a.create(CreateTerminalRequest(command: "/bin/sleep 600"))
        #expect(try await a.terminals().map(\.id) == [made.terminal.id])
        #expect(try await b.terminals().isEmpty)
        do {
            try await b.terminate(made.terminal.id)
            Issue.record("a controlOwn-only device ended another device's terminal")
        } catch BelfryClientError.http(let status, _, _) {
            #expect(status == 404)
        }
        #expect(try await a.terminals().first?.state == .running)
        try await running.shutdown()
    }

    /// Wrong tries on the codes share one PIN's tries (3): a device that tries a code out of turn
    /// fails without burning any, and once three wrong tries are spent every code left is gone.
    @Test func wrongTriesOnTheCodesShareOnePINsTries() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var options = sandbox.options
        options.devices = 3
        let running = try await Running.start(try sandbox.make(options))
        let codes = try #require(running.ready.pairingCodes)
        let outOfTurn = await Self.pair(running, in: sandbox, code: codes[1], name: "early")
        #expect(outOfTurn.exitCode == .failed && outOfTurn.stderr.contains("wrong PIN"), "\(outOfTurn.stderr)")
        let wrong = (0..<10_000).map { String(format: "%04d", $0) }.first { !codes.contains($0) }!
        #expect(await Self.pair(running, in: sandbox, code: wrong, name: "guess-1").exitCode == .failed)
        _ = try await Self.pairClient(running, in: sandbox, code: codes[0], name: "first")
        #expect(await Self.pair(running, in: sandbox, code: wrong, name: "guess-2").exitCode == .failed)
        // Three wrong tries: codes[1] and codes[2] are retired.
        let late = await Self.pair(running, in: sandbox, code: codes[1], name: "second")
        #expect(late.exitCode == .failed, "\(late.stdout)")
        #expect(running.server.host.devices?.all().map(\.name) == ["first"])
        try await running.shutdown()
    }

    /// `--permissions observeOthers`: the paired device sees and reads another device's terminal
    /// but may not create one, and doesn't see local ones.
    @Test func anObserveOnlyDeviceWatchesButMayNotCreate() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var options = sandbox.options
        options.permissions = [.observeOthers]
        let running = try await Running.start(try sandbox.make(options))
        #expect(running.ready.permissions == ["observeOthers"])
        let client = try await Self.pairClient(running, in: sandbox)
        #expect(running.server.host.devices?.all().map(\.permissions) == [[.observeOthers]])
        #expect(try await client.device().permissions == ["observeOthers"])

        let other = ClientIdentity(deviceName: "other", keyHash: String(repeating: "a", count: 64))
        let theirs = try await running.server.host.provider.create(CreateTerminalRequest(command: "/bin/sleep 600"), for: other)
        let local = try await UnixSocketLocalTierClient(socketPath: running.ready.socket, client: "tests")
            .create(LocalCreateRequest(arguments: ["/bin/sleep", "600"]))
        #expect(try await client.terminals().map(\.id) == [theirs.terminal.id])
        guard case .text(let output) = try await client.output(theirs.terminal.id) else {
            Issue.record("no text output")
            return
        }
        #expect(output.id == theirs.terminal.id)
        do {
            _ = try await client.output(local.terminal.id)
            Issue.record("a local terminal's output was served without observeLocal")
        } catch BelfryClientError.http(let status, _, _) {
            #expect(status == 404)
        }
        await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: this device may not create terminals",
                                                     code: BelfryErrorCode.notPermitted)) {
            _ = try await client.create(CreateTerminalRequest(command: "/bin/sleep 600"))
        }
        try await running.shutdown()
    }

    /// `--permissions observeLocal`: the paired device sees a terminal made on the local socket.
    @Test func anObserveLocalDeviceSeesLocalTerminals() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var options = sandbox.options
        options.permissions = try TestServerOptions.parsePermissions("observeLocal")
        let running = try await Running.start(try sandbox.make(options))
        #expect(running.ready.permissions == ["observeLocal"])
        let client = try await Self.pairClient(running, in: sandbox)
        let local = try await UnixSocketLocalTierClient(socketPath: running.ready.socket, client: "tests")
            .create(LocalCreateRequest(arguments: ["/bin/sleep", "600"]))
        #expect(try await client.terminals().map(\.id) == [local.terminal.id])
        guard case .text(let output) = try await client.output(local.terminal.id) else {
            Issue.record("no text output")
            return
        }
        #expect(output.id == local.terminal.id)
        await #expect(throws: BelfryClientError.self) { _ = try await client.create(CreateTerminalRequest(command: "/bin/sleep 600")) }
        try await running.shutdown()
    }

    @Test func aWrongCodeFailsAtOnceWithoutAsking() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let running = try await Running.start(try sandbox.make())
        let ready = running.ready
        let clientHome = sandbox.root.appendingPathComponent("client")
        let context = CLIContext(environment: ["BELFRY_CLIENT_HOME": clientHome.path], variant: .beta, remote: RemoteRunner())
        let wrong = ready.pairingCode == "0000" ? "0001" : "0000"
        let result = await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", wrong], context: context)
        #expect(result.exitCode == .failed)
        #expect(result.stderr.contains("wrong PIN; not paired"))
        #expect(result.stdout.isEmpty)
        #expect(running.server.host.devices?.all().isEmpty == true)
        let bad = await BelfryCLI.run(["hosts", "pair", ready.address, "--pin", "12345"], context: context)
        #expect(bad.exitCode == .usage)
        let noPerson = await BelfryCLI.run(["hosts", "pair", ready.address], context: context)
        #expect(noPerson.exitCode == .failed && noPerson.stderr.contains("(or pass --pin)"))
        try await running.shutdown()
    }
    #endif
}
