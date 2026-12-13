// InstanceTests.swift

#if os(macOS)
@testable import BelfryAppKit
#endif
@testable import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Synchronization
import Testing

/// A server's status as its socket answers it, or the error it fails with; records the clients
/// that connected and the pids it was asked to stop.
final class InstanceSocket: LocalTierClient, @unchecked Sendable {
    let state: Mutex<(report: BelfryStatusReport?, error: LocalTierError?, terminals: [TerminalInfo])>

    init(report: BelfryStatusReport? = nil, error: LocalTierError? = .unavailable("no socket"), terminals: [TerminalInfo] = []) {
        state = Mutex((report, report == nil ? error : nil, terminals))
    }

    func serverStatus() async throws -> BelfryStatusReport {
        let (report, error, _) = state.withLock { $0 }
        if let report { return report }
        throw error ?? .unavailable("no socket")
    }

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] {
        let (report, _, terminals) = state.withLock { $0 }
        guard report != nil else { throw LocalTierError.unavailable("no socket") }
        return terminals
    }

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

final class Connections: Sendable {
    let paths = Mutex<[String]>([])
}

/// Stops an `InstanceSocket` by pid.
final class InstanceStopper: ServerStopper, @unchecked Sendable {
    let sockets: [InstanceSocket]
    let stopped = Mutex<[Int32]>([])
    init(_ sockets: [InstanceSocket]) { self.sockets = sockets }

    func stop(pid: Int32) throws {
        stopped.withLock { $0.append(pid) }
        for socket in sockets { socket.state.withLock { if $0.report?.pid == pid { $0.report = nil } } }
    }
}

/// Records what install and uninstall were asked to do.
final class RecordingServices: InstanceServiceManager, @unchecked Sendable {
    let installed = Mutex<[InstanceServicePlan]>([])
    let uninstalled = Mutex<[String]>([])
    let wasInstalled: Bool
    init(wasInstalled: Bool = true) { self.wasInstalled = wasInstalled }

    func plan(for instance: BelfryInstance, hostExecutable: String) -> InstanceServicePlan {
        InstanceServicePlan(kind: "launchd", label: instance.launchAgentLabel, file: "/agents/\(instance.launchAgentLabel).plist",
                            contents: hostExecutable, commands: ["launchctl bootstrap gui/1 x"])
    }

    func isInstalled(_ instance: BelfryInstance) async -> Bool? { wasInstalled }
    func install(_ plan: InstanceServicePlan) async throws { installed.withLock { $0.append(plan) } }

    func uninstall(_ instance: BelfryInstance) async throws -> Bool {
        uninstalled.withLock { $0.append(instance.tag) }
        return wasInstalled
    }
}

@Suite(.timeLimit(.minutes(1))) struct InstanceTests {
    /// A registry in a fresh temporary folder (not created until written), with `home` for prod's
    /// and beta's folders.
    static func registry(home: URL? = nil, layout: BelfryInstanceRegistry.Layout = .macOS,
                         environment: [String: String] = [:]) -> BelfryInstanceRegistry {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bi-" + UUID().uuidString.prefix(8))
        return BelfryInstanceRegistry(root: base.appendingPathComponent("instances"), home: home ?? base.appendingPathComponent("home"),
                                      layout: layout, environment: environment)
    }

    static func cleanUp(_ registry: BelfryInstanceRegistry) {
        try? FileManager.default.removeItem(at: registry.root.deletingLastPathComponent())
    }

    @Test func tagsAreLowercaseLettersDigitsAndDashes() {
        for good in ["prod", "beta", "alpha", "a", "build-2", String(repeating: "x", count: 32)] {
            #expect(BelfryInstance.isValidTag(good))
        }
        for bad in ["", "Alpha", "-x", "a_b", "a b", "a.b", "../x", String(repeating: "x", count: 33), "é"] {
            #expect(!BelfryInstance.isValidTag(bad))
        }
    }

    /// prod and beta are adopted as they were: folders, sockets, ports, subsystems and labels.
    @Test func prodAndBetaKeepEverythingTheyHad() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let support = registry.home.appendingPathComponent("Library/Application Support")
        let prod = try #require(try registry.instance("prod"))
        let beta = try #require(try registry.instance("beta"))
        #expect(prod.dataFolder.path == support.appendingPathComponent("Belfry").path)
        #expect(beta.dataFolder.path == support.appendingPathComponent("co.sstools.Belfry.beta").path)
        #expect(prod.socketPath == BelfryVariant.socketPath(in: support.appendingPathComponent("Belfry")))
        #expect(prod.ports == .init(tailnet: 7620, web: 7621, api: 7622))
        #expect(beta.ports == .init(tailnet: 7630, web: 7631, api: 7632))
        #expect(prod.logSubsystem == "co.sstools.Belfry" && beta.logSubsystem == "co.sstools.Belfry.beta")
        #expect(prod.launchAgentLabel == "co.sstools.Belfry.host" && beta.launchAgentLabel == "co.sstools.Belfry.beta.host")
        #expect(prod.variant == .prod && beta.variant == .beta && prod.builtIn && beta.builtIn && !prod.configured)
        // Neither has a folder yet, so neither is listed.
        #expect(registry.all().isEmpty)

        // Once Belfry.app has migrated prod's data, prod is its folder.
        let migrated = support.appendingPathComponent("co.sstools.Belfry")
        try FileManager.default.createDirectory(at: migrated, withIntermediateDirectories: true)
        #if os(macOS)
        #expect(DataMigration.marker == ".migrated-from-legacy")
        #endif
        try Data().write(to: migrated.appendingPathComponent(".migrated-from-legacy"))
        #expect(try registry.instance("prod")?.dataFolder.path == migrated.path)
        try FileManager.default.createDirectory(at: support.appendingPathComponent("co.sstools.Belfry.beta"), withIntermediateDirectories: true)
        #expect(registry.all().map(\.tag) == ["prod", "beta"])
    }

    @Test func otherTagsGetTheirOwnBlockFolderAndLabels() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let alpha = try #require(try registry.instance("alpha"))
        #expect(alpha.ports == .init(tailnet: 7640, web: 7641, api: 7642))
        #expect(try registry.instance("gamma")?.ports == .init(tailnet: 7650, web: 7651, api: 7652))
        #expect(alpha.dataFolder.path == registry.root.appendingPathComponent("alpha/data").path)
        #expect(alpha.logSubsystem == "co.sstools.Belfry.alpha")
        #expect(alpha.launchAgentLabel == "co.sstools.Belfry.host.alpha")
        #expect(alpha.systemdUnit == "belfry-host@alpha.service")
        #expect(alpha.variant == .prod)
        #expect(try registry.instance("demo") == nil)
        #expect(throws: BelfryInstanceRegistry.Error.badTag("Demo")) { try registry.instance("Demo") }
    }

    @Test func alphaAndGammaAreListedWhileRunningWithoutAConfig() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        // A folder alone (an old data folder) doesn't list it.
        try FileManager.default.createDirectory(at: registry.defaultDataFolder("alpha"), withIntermediateDirectories: true)
        #expect(registry.all().isEmpty)

        let running = BelfryInstanceRunning(tag: "alpha", pid: 1, startedAt: Date(), instanceID: nil, webAddresses: [],
                                            apiPort: nil, socketPath: "", origin: nil, localOnly: true, dataFolder: "")
        try BelfryJSON.encoder().encode(running).write(to: registry.runningURL("alpha"))
        let socket = URL(fileURLWithPath: BelfryVariant.socketPath(in: registry.defaultDataFolder("gamma")))
        try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: socket)
        try FileManager.default.createDirectory(at: registry.defaultDataFolder("delta"), withIntermediateDirectories: true)
        try Data().write(to: registry.runningURL("delta"))

        let listed = registry.all()
        // delta has no fixed block, so without a config there's nothing to describe it.
        #expect(listed.map(\.tag) == ["alpha", "gamma"])
        #expect(listed.allSatisfy { !$0.configured })
        #expect(listed.first?.ports == .init(block: 7640))
    }

    @Test func createAllocatesTheNextFreeBlockAndWritesAPrivateConfig() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let demo = try registry.plan("demo", localOnly: true, now: now)
        #expect(demo.ports == .init(block: 7660))
        #expect(!FileManager.default.fileExists(atPath: registry.configURL("demo").path))
        try registry.create(demo)
        let attributes = try FileManager.default.attributesOfItem(atPath: registry.configURL("demo").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let data = try FileManager.default.attributesOfItem(atPath: demo.dataFolder.path)
        #expect((data[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let read = try #require(try registry.instance("demo"))
        #expect(read.ports == demo.ports && read.localOnly && read.configured && read.createdAt == now)
        #expect(read.dataFolder.path == registry.defaultDataFolder("demo").path)

        #expect(try registry.plan("next").ports == .init(block: 7670))
        #expect(try registry.plan("alpha").ports == .init(block: 7640))
        let custom = try registry.plan("custom", ports: .init(web: 9001))
        #expect(custom.ports == .init(tailnet: 7670, web: 9001, api: 7672))
        #expect(throws: BelfryInstanceRegistry.Error.portsInUse("demo", [7661])) { try registry.plan("clash", ports: .init(web: 7661)) }
        #expect(throws: BelfryInstanceRegistry.Error.exists("demo")) { try registry.plan("demo") }
        #expect(throws: BelfryInstanceRegistry.Error.portsInUse("prod", [7621])) { try registry.plan("near", ports: .init(web: 7621)) }
        #expect(throws: BelfryInstanceRegistry.Error.exists("demo")) { try registry.create(demo) }
        #expect(throws: BelfryInstanceRegistry.Error.builtIn("beta")) { try registry.plan("beta") }
        #expect(throws: BelfryInstanceRegistry.Error.badTag("-x")) { try registry.plan("-x") }
        #expect(registry.all().map(\.tag) == ["demo"])
    }

    @Test func removeKeepsDataUnlessAskedAndCreateReusesIt() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let demo = try registry.plan("demo")
        try registry.create(demo)
        try Data("key".utf8).write(to: demo.dataFolder.appendingPathComponent("device.key"))
        try registry.remove("demo", deleteData: false)
        #expect(try registry.instance("demo") == nil)
        #expect(FileManager.default.fileExists(atPath: demo.dataFolder.appendingPathComponent("device.key").path))
        try registry.create(try registry.plan("demo"))
        #expect(try Data(contentsOf: demo.dataFolder.appendingPathComponent("device.key")) == Data("key".utf8))
        try registry.remove("demo", deleteData: true)
        #expect(!FileManager.default.fileExists(atPath: registry.folder("demo").path))
        #expect(throws: BelfryInstanceRegistry.Error.notFound("demo")) { try registry.remove("demo", deleteData: false) }
        #expect(throws: BelfryInstanceRegistry.Error.builtIn("prod")) { try registry.remove("prod", deleteData: true) }
    }

    @Test func configsDecodeWithoutOptionalKeysAndIgnoreUnknownOnes() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        try FileManager.default.createDirectory(at: registry.folder("old"), withIntermediateDirectories: true)
        try Data(#"{"tag": "old", "ports": {"tailnet": 7700, "web": 7701, "api": 7702}, "future": true}"#.utf8)
            .write(to: registry.configURL("old"))
        let old = try #require(try registry.instance("old"))
        #expect(old.ports == .init(block: 7700) && !old.localOnly && old.origin == nil)
        // A config for prod can point it elsewhere; beta's ports can move.
        try FileManager.default.createDirectory(at: registry.folder("beta"), withIntermediateDirectories: true)
        try Data(#"{"tag": "beta", "ports": {"tailnet": 7630, "web": 7631, "api": 7632}, "localOnly": true}"#.utf8)
            .write(to: registry.configURL("beta"))
        let beta = try #require(try registry.instance("beta"))
        #expect(beta.dataFolder.path == registry.builtInDataFolder("beta").path && beta.localOnly)
        try Data(#"{"tag": "other", "ports": {"tailnet": 1, "web": 2, "api": 3}}"#.utf8).write(to: registry.configURL("old"))
        #expect(throws: BelfryInstanceRegistry.Error.self) { try registry.instance("old") }
    }

    @Test func linuxKeepsEverythingUnderXDGDataHome() throws {
        let home = URL(fileURLWithPath: "/home/me")
        #expect(BelfryInstanceRegistry(home: home, layout: .linux).root.path == "/home/me/.local/share/belfry/instances")
        let xdg = BelfryInstanceRegistry(home: home, layout: .linux, environment: ["XDG_DATA_HOME": "/data/me"])
        #expect(xdg.root.path == "/data/me/belfry/instances")
        #expect(try xdg.instance("prod")?.dataFolder.path == "/data/me/belfry/instances/prod/data")
        #expect(try xdg.instance("beta")?.ports == .init(block: 7630))
        #expect(BelfryInstanceRegistry(home: home, layout: .linux, environment: ["XDG_DATA_HOME": "relative"]).root.path
                == "/home/me/.local/share/belfry/instances")
        #expect(BelfryInstanceRegistry(home: home, layout: .macOS).root.path
                == "/home/me/Library/Application Support/co.sstools.Belfry.instances")
        #expect(BelfryInstanceRegistry.current(environment: ["BELFRY_INSTANCES_DIR": "/tmp/r"]).root.path == "/tmp/r")
    }

    @Test func runningFilesAreRemovedOnlyByTheirWriter() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let running = BelfryInstanceRunning(tag: "demo", pid: 42, startedAt: Date(timeIntervalSince1970: 5), instanceID: "i",
                                            webAddresses: ["127.0.0.1:7661"], apiPort: 7662, socketPath: "/s", origin: nil,
                                            localOnly: true, dataFolder: "/d")
        try registry.writeRunning(running)
        #expect(registry.readRunning("demo") == running)
        registry.removeRunning("demo", pid: 43)
        #expect(registry.readRunning("demo") != nil)
        registry.removeRunning("demo", pid: 42)
        #expect(registry.readRunning("demo") == nil)
    }

    @Test func serviceDefinitionsRunTheHostForTheTag() throws {
        let registry = Self.registry()
        let alpha = try #require(try registry.instance("alpha"))
        let plist = BelfryServiceDefinition.launchAgent(alpha, hostExecutable: "/opt/belfry-host", log: registry.logURL("alpha"))
        #expect(plist["Label"] as? String == "co.sstools.Belfry.host.alpha")
        #expect(plist["ProgramArguments"] as? [String] == ["/opt/belfry-host", "--instance", "alpha"])
        #expect((plist["KeepAlive"] as? [String: Bool])?["SuccessfulExit"] == false)
        let data = try BelfryServiceDefinition.launchAgentData(alpha, hostExecutable: "/opt/belfry-host", log: registry.logURL("alpha"))
        #expect(try PropertyListSerialization.propertyList(from: data, format: nil) is [String: Any])
        let unit = BelfryServiceDefinition.systemdTemplate(hostExecutable: "/opt/my belfry/belfry-host")
        #expect(unit.contains("ExecStart=\"/opt/my belfry/belfry-host\" --instance %i"))
        #expect(unit.contains("WantedBy=default.target") && unit.contains("UMask=0077"))
        #expect(BelfryServiceDefinition.systemdTemplate(hostExecutable: "/usr/bin/belfry-host").contains("ExecStart=/usr/bin/belfry-host --instance %i"))
    }

    // MARK: - Wire

    @Test func theInstanceTravelsOptionallyOnTheWire() throws {
        let old = try BelfryJSON.decoder().decode(ServerInfo.self, from: Data(#"{"name":"m","serverVersion":"x","protocolMin":1,"protocolMax":1,"keyHash":"ab"}"#.utf8))
        #expect(old.instance == nil)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(old), as: UTF8.self).contains("instance\""))
        let info = ServerInfo(name: "m", serverVersion: "x", keyHash: "ab", instanceID: "i-1", instance: "beta")
        let decoded = try BelfryJSON.decoder().decode(ServerInfo.self, from: try BelfryJSON.encoder().encode(info))
        #expect(decoded.instance == "beta" && decoded.instanceID == "i-1")
        #expect(ServerCapability.serverInstance == "server.instance")

        let report = StatusFixtures.report()
        let json = try BelfryJSON.encoder().encode(report)
        #expect(try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: json).instance == nil)
        var tagged = report
        tagged.instance = "alpha"
        #expect(try BelfryJSON.decoder().decode(BelfryStatusReport.self, from: try BelfryJSON.encoder().encode(tagged)).instance == "alpha")
    }

    @Test func txtCarriesTheInstance() throws {
        let keyHash = String(repeating: "ab", count: 32)
        let info = ServerInfo(name: "m", serverVersion: "x", keyHash: keyHash, instance: "alpha")
        let txt = BelfryServiceTXT(info: info)
        #expect(txt.pairs["instance"] == "alpha" && txt.pairs["variant"] == "prod")
        #expect(BelfryServiceTXT(recordData: txt.recordData)?.instance == "alpha")
        #expect(BelfryServiceTXT(keyHash: keyHash).pairs["instance"] == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "ab"])?.instance == nil)
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "ab", "instance": "Beta"])?.instance == "beta")
        #expect(BelfryServiceTXT(pairs: ["pmin": "1", "pmax": "1", "kh": "ab", "instance": "../x"])?.instance == nil)
    }

    #if os(macOS)
    @Test func theAppAcceptsItsInstanceOrAnOlderServersVariant() {
        var report = StatusFixtures.report(variant: "prod")
        report.instance = "beta"
        #expect(HostStatus(.success(report), variant: .beta) == .running(report))
        #expect(HostStatus(.success(report), variant: .prod) == .failed("the socket is served by beta, not prod"))
        #expect(HostStatus(.success(StatusFixtures.report(variant: "beta")), variant: .beta) == .running(StatusFixtures.report(variant: "beta")))
    }
    #endif

    // MARK: - belfry-host

    @Test func theHostServesTheInstanceItIsGiven() throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let beta = try HostOptions.parse(["--instance", "beta"], variant: .prod, registry: registry)
        #expect(beta.instance == "beta" && beta.port == 7631 && beta.tailnetPort == 7630 && beta.apiPort == 7632)
        #expect(beta.data.path == registry.builtInDataFolder("beta").path)
        let alias = try HostOptions.parse([], variant: .beta, registry: registry)
        #expect(alias.instance == "beta" && alias.data.path == beta.data.path && alias.socketPath == beta.socketPath)
        let alpha = try HostOptions.parse(["--instance", "alpha", "--port", "9000"], variant: .prod, registry: registry)
        #expect(alpha.instance == "alpha" && alpha.port == 9000 && alpha.apiPort == 7642)
        #expect(alpha.data.path == registry.defaultDataFolder("alpha").path)
        #expect(throws: HostOptions.ParseError.instance("no instance demo: create it with `belfry instance create demo`")) {
            try HostOptions.parse(["--instance", "demo"], variant: .prod, registry: registry)
        }
        #expect(throws: HostOptions.ParseError.missingValue("--instance")) { try HostOptions.parse(["--instance"], variant: .prod, registry: registry) }
        #expect(throws: HostOptions.ParseError.self) { try HostOptions.parse(["--instance", "BAD"], variant: .prod, registry: registry) }

        try registry.create(try registry.plan("demo", localOnly: true, origin: "http://localhost:7661"))
        let demo = try HostOptions.parse(["--instance", "demo"], variant: .prod, registry: registry)
        #expect(demo.port == 7661 && demo.tailnetPort == 7660 && demo.apiPort == 7662 && demo.localOnly)
        #expect(demo.origin == "http://localhost:7661")
        #expect(demo.socketPath == BelfryVariant.socketPath(in: registry.defaultDataFolder("demo")))
        #expect(BelfryHostMain.registersRunning(demo, registry: registry))
        let elsewhere = try HostOptions.parse(["--instance", "demo", "--data", "/tmp/elsewhere"], variant: .prod, registry: registry)
        #expect(elsewhere.socketPath == "/tmp/elsewhere/run/belfry.sock")
        #expect(!BelfryHostMain.registersRunning(elsewhere, registry: registry))
        #expect(HostOptions.usage(.prod).contains("--instance TAG"))
    }

    @Test func aRunningHostReportsItsInstanceAndWritesItsLiveStatus() async throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        var configuration = RunningHost.configuration(folder: folder)
        configuration.instance = "alpha"
        configuration.registry = registry
        #expect(configuration.cliCommand == "belfry --instance alpha")
        #expect(configuration.variantLabel == .prod)
        let running = try await RunningHost.start(configuration, folder: folder)
        let live = try #require(registry.readRunning("alpha"))
        #expect(live.pid == getpid() && live.socketPath == running.ready.socketPath && live.apiPort == running.ready.apiPort)
        #expect(live.instanceID == configuration.instanceID && live.webAddresses == running.ready.webAddresses)
        let report = await running.host.statusReport()
        #expect(report.instance == "alpha" && report.variant == "prod")
        #expect(running.host.api?.configuration.info.instance == "alpha")
        #expect(running.host.local.configuration.info.instance == "alpha")
        try await running.shutdown()
        #expect(registry.readRunning("alpha") == nil)
    }

    // MARK: - BelfryShell services

    final class Commands: @unchecked Sendable {
        let calls = Mutex<[[String]]>([])
        let answer: @Sendable ([String]) -> (Int32, String)
        init(_ answer: @escaping @Sendable ([String]) -> (Int32, String)) { self.answer = answer }
        var runner: ServiceCommandRunner {
            { executable, arguments in
                let call = [executable] + arguments
                self.calls.withLock { $0.append(call) }
                return self.answer(call)
            }
        }
    }

    @Test func theLaunchAgentManagerWritesThePlistAndBootstrapsIt() async throws {
        let registry = Self.registry()
        defer { Self.cleanUp(registry) }
        let agents = registry.root.deletingLastPathComponent().appendingPathComponent("LaunchAgents")
        let loaded = Mutex(false)
        let commands = Commands { call in
            switch call[1] {
            case "print": return loaded.withLock { $0 } ? (0, "gui/501/x = {\n\tpid = 9\n}") : (113, "Could not find service")
            case "bootstrap":
                loaded.withLock { $0 = true }
                return (0, "")
            case "bootout":
                loaded.withLock { $0 = false }
                return (0, "")
            default: return (1, "no")
            }
        }
        let manager = LaunchAgentServiceManager(registry: registry, launchAgents: agents, uid: 501, run: commands.runner)
        let alpha = try #require(try registry.instance("alpha"))
        let plan = manager.plan(for: alpha, hostExecutable: "/opt/belfry-host")
        #expect(plan.file == agents.appendingPathComponent("co.sstools.Belfry.host.alpha.plist").path)
        #expect(plan.commands == ["launchctl bootstrap gui/501 \(plan.file)"])
        #expect(await manager.isInstalled(alpha) == false)
        try await manager.install(plan)
        let written = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: plan.file)), format: nil) as? [String: Any]
        #expect(written?["ProgramArguments"] as? [String] == ["/opt/belfry-host", "--instance", "alpha"])
        #expect(await manager.isInstalled(alpha) == true)
        #expect(try await manager.uninstall(alpha))
        #expect(!FileManager.default.fileExists(atPath: plan.file))
        #expect(try await manager.uninstall(alpha) == false)
        let calls = commands.calls.withLock { $0 }
        #expect(calls.contains(["/bin/launchctl", "bootstrap", "gui/501", plan.file]))
        #expect(calls.contains(["/bin/launchctl", "bootout", "gui/501/co.sstools.Belfry.host.alpha"]))
        #expect(calls.filter { $0[1] == "bootout" }.count == 1)

        let prod = try #require(try registry.instance("prod"))
        await #expect(throws: LaunchdError.self) { try await manager.install(manager.plan(for: prod, hostExecutable: "/x")) }
    }

    @Test func theSystemdManagerEnablesTheTemplatesInstance() async throws {
        let registry = Self.registry(layout: .linux)
        defer { Self.cleanUp(registry) }
        let units = registry.root.deletingLastPathComponent().appendingPathComponent("systemd")
        let enabled = Mutex(false)
        let commands = Commands { call in
            switch call[2] {
            case "is-enabled": return (enabled.withLock { $0 } ? 0 : 1, "")
            case "enable":
                enabled.withLock { $0 = true }
                return (0, "")
            case "disable":
                enabled.withLock { $0 = false }
                return (0, "")
            default: return (0, "")
            }
        }
        let manager = SystemdServiceManager(unitFolder: units, systemctl: "/usr/bin/systemctl", run: commands.runner)
        let alpha = try #require(try registry.instance("alpha"))
        let plan = manager.plan(for: alpha, hostExecutable: "/usr/local/bin/belfry-host")
        #expect(plan.label == "belfry-host@alpha.service")
        #expect(plan.file == units.appendingPathComponent("belfry-host@.service").path)
        try await manager.install(plan)
        #expect(try String(contentsOfFile: plan.file, encoding: .utf8).contains("ExecStart=/usr/local/bin/belfry-host --instance %i"))
        #expect(await manager.isInstalled(alpha) == true)
        #expect(try await manager.uninstall(alpha))
        #expect(try await manager.uninstall(alpha) == false)
        #expect(FileManager.default.fileExists(atPath: plan.file))
        let calls = commands.calls.withLock { $0 }.map { $0.dropFirst().joined(separator: " ") }
        #expect(calls.contains("--user daemon-reload") && calls.contains("--user enable --now belfry-host@alpha.service")
                && calls.contains("--user disable --now belfry-host@alpha.service"))
    }

    @Test func tailscaleServeMappingIsReadFromItsJSON() {
        let serve = Data(#"{"TCP":{"7620":{"HTTPS":true}},"Web":{"mini.tail.ts.net:7620":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7621"}}},"mini.tail.ts.net:7640":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9999"}}}}}"#.utf8)
        let snapshot = TailscaleSnapshot(status: Data(#"{"Self":{"DNSName":"mini.tail.ts.net."}}"#.utf8), serve: serve)
        #expect(snapshot.dnsName == "mini.tail.ts.net")
        #expect(snapshot.serveMapping(tailnetPort: 7620, webPort: 7621) == .mapped)
        #expect(snapshot.serveMapping(tailnetPort: 7640, webPort: 7641) == .elsewhere)
        #expect(snapshot.serveMapping(tailnetPort: 7650, webPort: 7651) == .notMapped)
        #expect(TailscaleSnapshot().serveMapping(tailnetPort: 7620, webPort: 7621) == .unknown)
        #expect(TailscaleSnapshot().dnsName == nil)
    }
}

/// `belfry instances`, `urls`, `instance create|remove` and `--instance` against a temporary
/// registry and in-memory sockets.
@Suite(.timeLimit(.minutes(1))) struct InstanceCLITests {
    static func report(instance: String?, pid: Int32 = 42, tailnet: UInt16? = 7620, web: UInt16 = 7621,
                       api: UInt16? = 7622, origin: String? = nil) -> BelfryStatusReport {
        var report = StatusFixtures.report(api: api, running: 2, origin: origin)
        report.pid = pid
        report.ports = .init(web: web, tailnet: tailnet, api: api, socket: "/s")
        report.instance = instance
        report.devices = []
        return report
    }

    struct Setup {
        let registry: BelfryInstanceRegistry
        let sockets: [String: InstanceSocket]
        let connections = Connections()
        var services: any InstanceServiceManager = RecordingServices()
        var stopper: any ServerStopper = RefusingStopper()
        var interactive = false
        var answer: String?
        var listening: Set<UInt16> = []
        var lineage: [Int32] = [1]
        var tailscale = TailscaleSnapshot()
        var hasBonjour = true
        var interfaces: [InterfaceAddress] = []

        func run(_ arguments: [String], env: [String: String] = [:], variant: BelfryVariant = .prod) async -> CLIOutput {
            let sockets = sockets
            let connections = connections
            let answer = answer
            let listening = listening
            let lineage = lineage
            let tailscale = tailscale
            let interactive = interactive
            let interfaces = interfaces
            let context = CLIContext(
                environment: env, variant: variant, defaultSocket: (try? registry.instance(variant.defaultInstance))??.socketPath,
                sleep: { _ in },
                connect: { path, _ in
                    connections.paths.withLock { $0.append(path) }
                    return sockets[path] ?? InstanceSocket()
                },
                isInteractive: { interactive }, readLine: { answer },
                stopper: stopper, lineage: { lineage }, registry: registry, services: services,
                tailscale: { tailscale }, localHostName: { "mini" }, hasBonjour: hasBonjour, interfaceAddresses: { interfaces },
                portListening: { listening.contains($0) },
                hostExecutable: "/opt/belfry/belfry-host")
            return await BelfryCLI.run(arguments, context: context)
        }
    }

    /// prod (folder only), beta (running), alpha (created, stopped), demo (local only, running).
    static func setup() throws -> Setup {
        let registry = InstanceTests.registry()
        let support = registry.home.appendingPathComponent("Library/Application Support")
        for name in ["Belfry", "co.sstools.Belfry.beta"] {
            try FileManager.default.createDirectory(at: support.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try registry.create(try registry.plan("alpha"))
        try registry.create(try registry.plan("demo", localOnly: true))
        let beta = try #require(try registry.instance("beta"))
        let demo = try #require(try registry.instance("demo"))
        return Setup(registry: registry, sockets: [
            beta.socketPath: InstanceSocket(report: report(instance: "beta", pid: 70, tailnet: 7630, web: 7631, api: 7632,
                                                           origin: "https://mini.tail.ts.net:7630")),
            demo.socketPath: InstanceSocket(report: report(instance: "demo", pid: 71, tailnet: nil, web: 7661, api: nil,
                                                           origin: "http://localhost:7661")),
        ])
    }

    @Test func instancesListsRunningAndStoppedServers() async throws {
        var setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        setup.listening = [7621]
        let text = await setup.run(["instances"])
        #expect(text.exitCode == .ok)
        let lines = text.stdout.split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("TAG"))
        #expect(lines[1].hasPrefix("prod   unreachable"))
        #expect(lines[2].hasPrefix("beta   running") && lines[2].contains("70") && lines[2].contains("7630/7631/7632"))
        #expect(lines[3].hasPrefix("alpha  stopped") && lines[3].contains("7640/7641/7642"))
        #expect(lines[4].hasPrefix("demo   running") && lines[4].contains("7660/7661/off"))
        #expect(text.stdout.contains("prod: something listens on 127.0.0.1:7621"))

        let json = await setup.run(["instances", "--json"])
        let entries = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [[String: Any]])
        #expect(entries.map { $0["tag"] as? String } == ["prod", "beta", "alpha", "demo"])
        #expect(entries.map { $0["state"] as? String } == ["unreachable", "running", "stopped", "running"])
        #expect(entries[1]["pid"] as? Int == 70 && entries[1]["terminals"] as? Int == 2 && entries[1]["pairedDevices"] as? Int == 0)
        #expect(entries[1]["service"] as? String == BelfryInstance.serviceLabel("beta"))
        #expect(entries[3]["localOnly"] as? Bool == true && entries[3]["apiOff"] as? Bool == true)
        #expect(entries[2]["service"] as? String == BelfryInstance.serviceLabel("alpha") && entries[2]["builtIn"] as? Bool == false)
    }

    @Test func aSocketThatAnswersAsAnotherInstanceIsNoted() async throws {
        let registry = InstanceTests.registry()
        defer { InstanceTests.cleanUp(registry) }
        try registry.create(try registry.plan("alpha"))
        let alpha = try #require(try registry.instance("alpha"))
        let setup = Setup(registry: registry, sockets: [alpha.socketPath: InstanceSocket(report: Self.report(instance: "beta"))])
        let json = await setup.run(["instances", "--json"])
        #expect(json.stdout.contains("its socket answers as instance beta"))
        let failing = Setup(registry: registry, sockets: [alpha.socketPath: InstanceSocket(error: .refused("nope"))])
        #expect(await failing.run(["instances", "--json"]).stdout.contains(#""state":"unreachable""#))
    }

    @Test func urlsPrintsLocalTailnetAndDeviceAddresses() async throws {
        var setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        setup.tailscale = TailscaleSnapshot(
            status: Data(#"{"Self":{"DNSName":"mini.tail.ts.net."}}"#.utf8),
            serve: Data(#"{"Web":{"mini.tail.ts.net:7630":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:7631"}}}}}"#.utf8))
        let all = await setup.run(["urls", "--json"])
        let list = try #require(try JSONSerialization.jsonObject(with: Data(all.stdout.utf8)) as? [[String: Any]])
        #expect(list.map { $0["tag"] as? String } == ["prod", "beta", "alpha", "demo"])
        let beta = try #require(list.first { $0["tag"] as? String == "beta" })
        let web = try #require(beta["web"] as? [String: Any])
        #expect(web["local"] as? String == "http://localhost:7631")
        #expect(web["tailnet"] as? String == "https://mini.tail.ts.net:7630")
        #expect(web["tailscaleServe"] as? String == "mapped" && web["serveCommand"] == nil)
        let api = try #require(beta["api"] as? [String: Any])
        #expect(api["local"] as? String == "mini.local:7632" && api["tailnet"] as? String == "mini.tail.ts.net:7632")
        let alpha = try #require((list.first { $0["tag"] as? String == "alpha" })?["web"] as? [String: Any])
        #expect(alpha["tailscaleServe"] as? String == "notMapped")
        #expect(alpha["serveCommand"] as? String == "tailscale serve --bg --https=7640 http://127.0.0.1:7641")
        let demo = try #require(list.first { $0["tag"] as? String == "demo" })
        #expect((demo["web"] as? [String: Any])?["localOnly"] as? Bool == true && demo["api"] == nil)

        let one = await setup.run(["urls", "--instance", "beta", "--json"])
        #expect((try JSONSerialization.jsonObject(with: Data(one.stdout.utf8)) as? [String: Any])?["tag"] as? String == "beta")
        let text = await setup.run(["--instance", "demo", "urls"])
        #expect(text.stdout.contains("demo (running)") && text.stdout.contains("web, tailnet        local only")
                && text.stdout.contains("device API          off"))
        let alphaText = await setup.run(["urls", "--instance", "alpha"])
        #expect(alphaText.stdout.contains("(not mapped by tailscale serve)") && alphaText.stdout.contains("to map it: tailscale serve"))
        let betaText = await setup.run(["urls", "--instance", "beta"])
        #expect(betaText.stdout.contains("  device API (add the server in Batty at one of these)\n"
            + "    mini.tail.ts.net:7632  (recommended: tailnet name)\n    mini.local:7632        (Bonjour, same network)\n"))
        #expect(await setup.run(["urls", "--instance", "nope"]).exitCode == .notFound)
        #expect(await setup.run(["urls", "--instance", "No"]).exitCode == .usage)
    }

    /// Issue 0107: the device API addresses in `pair`'s order; no `.local` without Bonjour; no web
    /// lines when the web UI is off (a running host without it, or a stopped one on Linux).
    @Test func urlsListsEveryDeviceAddressAndLeavesOutAWebUIThatIsOff() async throws {
        let registry = InstanceTests.registry(layout: .linux)
        defer { InstanceTests.cleanUp(registry) }
        try registry.create(try registry.plan("alpha"))
        let beta = try #require(try registry.instance("beta"))
        var report = Self.report(instance: "beta", tailnet: nil, web: 7631, api: 7632)
        report.ports.web = nil
        var setup = Setup(registry: registry, sockets: [beta.socketPath: InstanceSocket(report: report)])
        setup.hasBonjour = false
        setup.interfaces = [InterfaceAddress(interface: "eth0", address: "192.168.4.50"),
                            InterfaceAddress(interface: "docker0", address: "172.17.0.1")]
        setup.tailscale = TailscaleSnapshot(status: DeviceAddressesTests.yoyoStatus)
        let text = await setup.run(["urls", "--instance", "beta"])
        #expect(text.stdout == """
            beta (running)
              web                 off
              device API (add the server in Batty at one of these)
                yoyo.sawfish-byzantine.ts.net:7632  (recommended: tailnet name)
                100.101.102.103:7632                (tailnet IPv4)
                [fd7a:115c:a1e0::1234:5678]:7632    (tailnet IPv6)
                192.168.4.50:7632                   (LAN IPv4)

            """)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(await setup.run(["urls", "--instance", "beta", "--json"]).stdout.utf8))
            as? [String: Any])
        #expect(json["web"] == nil)
        let api = try #require(json["api"] as? [String: Any])
        #expect(api["local"] == nil && api["tailnet"] as? String == "yoyo.sawfish-byzantine.ts.net:7632")
        #expect((api["addresses"] as? [[String: Any]])?.count == 4)

        let stopped = await setup.run(["urls", "--instance", "alpha"])
        #expect(stopped.stdout.contains("alpha (stopped)\n  web                 off\n") && !stopped.stdout.contains("web, tailnet"))

        setup.tailscale = TailscaleSnapshot()
        let noTailscale = await setup.run(["urls", "--instance", "beta"])
        #expect(noTailscale.stdout.contains("    192.168.4.50:7632  (recommended: LAN IPv4)\n"))
        #expect(noTailscale.stdout.contains("Tailscale isn't available"))
    }

    @Test func instanceCreateSaysHowToPairAndWhere() async throws {
        let registry = InstanceTests.registry()
        defer { InstanceTests.cleanUp(registry) }
        var setup = Setup(registry: registry, sockets: [:])
        setup.tailscale = TailscaleSnapshot(status: DeviceAddressesTests.yoyoStatus)
        let text = await setup.run(["instance", "create", "demo"])
        #expect(text.stdout.contains("pair a device once it runs (a person, in a terminal): belfry --instance demo pair\n"
            + "  in Batty: Settings › Remote Terminals › Add Server…, enter yoyo.sawfish-byzantine.ts.net:7662\n"
            + "  every address: belfry urls --instance demo\n"))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(await setup.run(["instance", "create", "other", "--json"]).stdout.utf8))
            as? [String: Any])
        #expect(json["pair"] as? String == "belfry --instance other pair")
        #expect((json["deviceAddresses"] as? [[String: Any]])?.first?["address"] as? String == "yoyo.sawfish-byzantine.ts.net:7672")
    }

    @Test func instancePicksTheSocket() async throws {
        let setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        let beta = try #require(try setup.registry.instance("beta"))
        let demo = try #require(try setup.registry.instance("demo"))
        let prod = try #require(try setup.registry.instance("prod"))
        func socket(_ arguments: [String], env: [String: String] = [:], variant: BelfryVariant = .prod) async -> String? {
            setup.connections.paths.withLock { $0 = [] }
            _ = await setup.run(arguments, env: env, variant: variant)
            return setup.connections.paths.withLock { $0.first }
        }
        #expect(await socket(["diagnostics"]) == prod.socketPath)
        #expect(await socket(["diagnostics"], variant: .beta) == beta.socketPath)
        #expect(await socket(["diagnostics", "--instance", "demo"]) == demo.socketPath)
        #expect(await socket(["--instance", "demo", "diagnostics"]) == demo.socketPath)
        #expect(await socket(["--instance=demo", "diagnostics"]) == demo.socketPath)
        // --instance beats BELFRY_SOCKET (set in every Belfry shell); BELFRY_SOCKET beats BELFRY_INSTANCE.
        #expect(await socket(["diagnostics", "--instance", "demo"], env: ["BELFRY_SOCKET": "/x/s.sock"]) == demo.socketPath)
        #expect(await socket(["diagnostics"], env: ["BELFRY_SOCKET": "/x/s.sock", "BELFRY_INSTANCE": "demo"]) == "/x/s.sock")
        #expect(await socket(["diagnostics"], env: ["BELFRY_INSTANCE": "demo"]) == demo.socketPath)
        #expect(await socket(["diagnostics", "--instance", "demo", "--socket", "/y/s.sock"]) == "/y/s.sock")
        #expect(await setup.run(["diagnostics", "--instance", "nope"]).exitCode == .notFound)
        #expect(await setup.run(["--instance", "demo", "diagnostics", "--instance", "beta"]).exitCode == .usage)
        #expect(await setup.run(["--instance"]).exitCode == .usage)
        let diagnostics = await setup.run(["--instance", "demo", "diagnostics"])
        #expect(diagnostics.stdout.contains("(instance demo, variant prod)"))
    }

    @Test func createPrintsWhatItWouldRegister() async throws {
        let setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        let text = await setup.run(["instance", "create", "gamma"])
        #expect(text.exitCode == .ok)
        #expect(text.stdout.hasPrefix("created gamma\n  ports      tailnet 7650, web 7651, api 7652"))
        #expect(text.stdout.contains("service    co.sstools.Belfry.host.gamma (not installed)"))
        #expect(text.stdout.contains("run it by hand: /opt/belfry/belfry-host --instance gamma"))
        #expect(text.stdout.contains("tailscale serve --bg --https=7650 http://127.0.0.1:7651"))
        #expect(try setup.registry.instance("gamma")?.configured == true)
        #expect((setup.services as? RecordingServices)?.installed.withLock { $0 }.isEmpty == true)

        let json = await setup.run(["instance", "create", "lab", "--local-only", "--port", "9100", "--json"])
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        let instance = try #require(object["instance"] as? [String: Any])
        #expect(instance["tag"] as? String == "lab" && instance["localOnly"] as? Bool == true)
        #expect((instance["ports"] as? [String: Int]) == ["tailnet": 7670, "web": 9100, "api": 7672])
        #expect(object["installed"] as? Bool == false && object["tailscaleServe"] == nil)
        #expect((object["service"] as? [String: Any])?["label"] as? String == "co.sstools.Belfry.host.lab")

        #expect(await setup.run(["instance", "create", "lab"]).exitCode == .failed)
        #expect(await setup.run(["instance", "create", "prod"]).stderr.contains("prod is built in"))
        #expect(await setup.run(["instance", "create", "Bad"]).exitCode == .usage)
        #expect(await setup.run(["instance", "create"]).exitCode == .usage)
        #expect(await setup.run(["instance", "create", "x", "--port", "0"]).exitCode == .usage)
        #expect(await setup.run(["instance"]).exitCode == .usage)
        #expect(await setup.run(["instance", "list"]).exitCode == .usage)
    }

    /// No app registers prod and beta on Linux, so `create <built-in> --install` installs them there.
    @Test func linuxInstallsTheBuiltInsAndTheMacLeavesThemToTheApp() async throws {
        let mac = try Self.setup()
        defer { InstanceTests.cleanUp(mac.registry) }
        #expect(await mac.run(["instance", "create", "beta", "--install", "--yes"]).stderr.contains("built in"))

        let registry = InstanceTests.registry(layout: .linux)
        defer { InstanceTests.cleanUp(registry) }
        let services = RecordingServices()
        var linux = Setup(registry: registry, sockets: [:])
        linux.services = services
        let installed = await linux.run(["instance", "create", "beta", "--install", "--yes"])
        #expect(installed.exitCode == .ok && installed.stdout.hasPrefix("beta exists"))
        #expect(services.installed.withLock { $0.count } == 1)
        #expect(try registry.instance("beta")?.configured == false)
        #expect(await linux.run(["instance", "create", "beta"]).stderr.contains("built in"))
    }

    @Test func installNeedsAPersonOrYesAndNeverAnAgent() async throws {
        var setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        let services = RecordingServices()
        setup.services = services
        let refused = await setup.run(["instance", "create", "gamma", "--install"])
        #expect(refused.exitCode == .failed && refused.stderr.contains("needs a person"))
        #expect(try setup.registry.instance("gamma")?.configured != true)

        setup.interactive = true
        setup.answer = "n"
        #expect(await setup.run(["instance", "create", "gamma", "--install"]).stderr.contains("nothing changed"))
        setup.answer = "y"
        let installed = await setup.run(["instance", "create", "gamma", "--install"])
        #expect(installed.exitCode == .ok && installed.stdout.contains("(installed and started)"))
        #expect(services.installed.withLock { $0.map(\.label) } == ["co.sstools.Belfry.host.gamma"])
        #expect(services.installed.withLock { $0.first?.contents } == "/opt/belfry/belfry-host")

        // An instance created earlier is installed by create --install.
        setup.interactive = false
        let later = await setup.run(["instance", "create", "alpha", "--install", "--yes"])
        #expect(later.exitCode == .ok && later.stdout.hasPrefix("alpha exists"))
        #expect(services.installed.withLock { $0.count } == 2)

        // From inside an agent terminal of the server this shell belongs to: refused even with --yes.
        let beta = try #require(try setup.registry.instance("beta"))
        let agent = TerminalInfo(id: "t9", title: "claude", pid: 4242, createdAt: Date(), columns: 80, rows: 24, purpose: .agent)
        setup.sockets[beta.socketPath]?.state.withLock { $0.terminals = [agent] }
        setup.lineage = [77, 4242, 1]
        let fromAgent = await setup.run(["instance", "create", "next", "--install", "--yes"], env: ["BELFRY_SOCKET": beta.socketPath])
        #expect(fromAgent.exitCode == .failed && fromAgent.stderr.contains("inside agent terminal t9"))
        let removeFromAgent = await setup.run(["instance", "remove", "alpha", "--yes"], env: ["BELFRY_SOCKET": beta.socketPath])
        #expect(removeFromAgent.stderr.contains("inside agent terminal t9"))
    }

    @Test func removeStopsUnregistersAndKeepsDataUnlessAsked() async throws {
        var setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        let services = RecordingServices(wasInstalled: false)
        setup.services = services
        let demo = try #require(try setup.registry.instance("demo"))
        let socket = try #require(setup.sockets[demo.socketPath])
        let stopper = InstanceStopper([socket])
        setup.stopper = stopper

        #expect(await setup.run(["instance", "remove", "demo"]).stderr.contains("needs a person"))
        #expect(await setup.run(["instance", "remove", "beta", "--yes"]).stderr.contains("beta is built in"))
        #expect(await setup.run(["instance", "remove", "gamma", "--yes"]).exitCode == .notFound)

        let removed = await setup.run(["instance", "remove", "demo", "--yes", "--json"])
        #expect(removed.exitCode == .ok)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(removed.stdout.utf8)) as? [String: Any])
        #expect(object["stoppedPID"] as? Int == 71 && object["unregistered"] as? Bool == false && object["deletedData"] as? Bool == false)
        #expect(stopper.stopped.withLock { $0 } == [71])
        #expect(services.uninstalled.withLock { $0 } == ["demo"])
        #expect(try setup.registry.instance("demo") == nil)
        #expect(FileManager.default.fileExists(atPath: demo.dataFolder.path))

        let deleted = await setup.run(["instance", "remove", "alpha", "--yes", "--delete-data"])
        #expect(deleted.exitCode == .ok && deleted.stdout.contains("deleted"))
        #expect(!FileManager.default.fileExists(atPath: setup.registry.folder("alpha").path))
    }

    @Test func aServerThatWontStopIsNotRemoved() async throws {
        var setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        setup.stopper = RefusingStopper()
        let result = await setup.run(["instance", "remove", "demo", "--yes"])
        #expect(result.exitCode == .failed && result.stderr.contains("can't stop pid 71"))
        #expect(try setup.registry.instance("demo")?.configured == true)
    }

    @Test func serverStartUsesTheInstancesLabel() async throws {
        let setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        let result = await setup.run(["server", "start", "--instance", "alpha"])
        #if os(macOS)
        #expect(result.stderr.contains("can't ask launchd about co.sstools.Belfry.host.alpha"))
        #else
        #expect(result.stderr.contains("can't ask systemd about belfry-host@alpha.service"))
        #endif
    }

    @Test func theVerbsAreDocumented() async throws {
        let setup = try Self.setup()
        defer { InstanceTests.cleanUp(setup.registry) }
        let capabilities = await setup.run(["capabilities"])
        for verb in ["instances", "urls", "instance"] { #expect(capabilities.stdout.contains("\n\(verb) ")) }
        #expect(capabilities.stdout.contains("--instance <tag>") && capabilities.stdout.contains("BELFRY_INSTANCE"))
        let context = await setup.run(["context"])
        #expect(context.stdout.contains("`belfry instances`") && context.stdout.contains("`--instance <tag>`"))
        let help = await setup.run(["help", "instance"])
        #expect(help.stdout.contains("--install") && help.stdout.contains("refused from agent processes"))
    }
}
