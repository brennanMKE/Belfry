// AppKitTests.swift

@testable import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import Foundation
import Synchronization
import Testing

@Suite struct AppLayoutTests {
    let home = URL(fileURLWithPath: "/Users/someone")

    @Test func prodMovesToItsBundleIDFolderAndPassesIt() {
        let layout = BelfryAppLayout(variant: .prod, home: home)
        #expect(layout.dataFolder.path == "/Users/someone/Library/Application Support/co.sstools.Belfry")
        #expect(layout.socketPath == "/Users/someone/Library/Application Support/co.sstools.Belfry/run/belfry.sock")
        #expect(layout.legacyDataFolder?.path == "/Users/someone/Library/Application Support/Belfry")
        #expect(layout.legacySocketPath == "/Users/someone/Library/Application Support/Belfry/run/belfry.sock")
        #expect(layout.legacyAgentLabel == "co.sstools.belfry-host")
        #expect(layout.legacyAgentPlist?.path == "/Users/someone/Library/LaunchAgents/co.sstools.belfry-host.plist")
        #expect(layout.agentLabel == "co.sstools.Belfry.host")
        #expect(layout.agentPlistName == "co.sstools.Belfry.host.plist")
        #expect(layout.hostArguments == ["--data", "~/Library/Application Support/co.sstools.Belfry"])
        #expect(layout.tailscaleServeCommand == "tailscale serve --bg --https=7620 http://127.0.0.1:7621")
        // The prod CLI's default is unchanged until the app owns the folder.
        #expect(BelfryVariant.prod.dataFolder.lastPathComponent == "Belfry")
    }

    @Test func betaKeepsItsOwnFolderAndHasNoLegacy() {
        let layout = BelfryAppLayout(variant: .beta, home: home)
        #expect(layout.dataFolder.lastPathComponent == "co.sstools.Belfry.beta")
        #expect(layout.dataFolder.lastPathComponent == BelfryVariant.beta.dataFolder.lastPathComponent)
        #expect(layout.legacyDataFolder == nil && layout.legacyAgentLabel == nil && layout.legacyAgentPlist == nil)
        #expect(layout.agentPlistName == "co.sstools.Belfry.beta.host.plist")
        #expect(layout.hostArguments.isEmpty)
        #expect(DataMigration(layout: layout) == nil)
        #expect(layout.tailscaleServeCommand.contains("--https=7630") && layout.tailscaleServeCommand.contains(":7631"))
    }

    @Test func variantFromBundleIdentifier() {
        #expect(BelfryVariant(bundleIdentifier: "co.sstools.Belfry") == .prod)
        #expect(BelfryVariant(bundleIdentifier: "co.sstools.Belfry.beta") == .beta)
        #expect(BelfryVariant(bundleIdentifier: "co.sstools.Batty") == nil)
        #expect(BelfryVariant(bundleIdentifier: nil) == nil)
    }

    /// The plists the app bundles must match the layout, so the label, program and data folder
    /// are defined once.
    @Test func bundledLaunchAgentPlistsMatchTheLayout() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for variant in BelfryVariant.allCases {
            let layout = BelfryAppLayout(variant: variant)
            let url = repo.appendingPathComponent("App/Config/LaunchAgents/\(layout.agentPlistName)")
            let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
                as? NSDictionary)
            #expect(plist == layout.launchAgentPlist as NSDictionary, "\(url.lastPathComponent)")
        }
    }
}

@Suite struct HostStatusTests {
    static func report(variant: String = "prod", api: UInt16? = 7622, running: Int = 3, origin: String? = "https://mini.tail.ts.net:7620",
                       waiting: Int = 0) -> BelfryStatusReport {
        BelfryStatusReport(
            variant: variant, name: "mini", pid: 42, startedAt: Date(timeIntervalSince1970: 0), uptimeSeconds: 5,
            ports: .init(web: 7621, tailnet: 7620, api: api, socket: "/tmp/s"), key: nil,
            terminals: .init(running: running, ended: 1, runningByPurpose: ["user": running]),
            limits: .init(server: ServerUsage(active: running, limit: 128), activePerCreator: 32, agentPerCreator: 16,
                          createsPerMinute: 30, serverCreatesPerMinute: 120, observersPerTerminal: 8),
            devices: nil, pairing: .init(open: waiting > 0, waiting: waiting), account: .init(enabled: false), origin: origin)
    }

    @Test func summarizesARunningHost() {
        let status = HostStatus(.success(Self.report()), variant: .prod)
        #expect(status.summary == "Serving on mini:7622 · 3 terminals")
        #expect(status.webURL == URL(string: "https://mini.tail.ts.net:7620"))
        #expect(HostStatus(.success(Self.report(running: 1)), variant: .prod).summary == "Serving on mini:7622 · 1 terminal")
        #expect(HostStatus(.success(Self.report(api: nil, running: 0)), variant: .prod).summary
            == "Serving mini on 127.0.0.1:7621 (no device API) · 0 terminals")
        #expect(HostStatus(.success(Self.report(waiting: 2)), variant: .prod).waitingPairings == 2)
    }

    @Test func anOlderHostHasNoWebURL() {
        #expect(HostStatus(.success(Self.report(origin: nil)), variant: .prod).webURL == nil)
    }

    @Test func classifiesFailures() {
        #expect(HostStatus(.failure(LocalTierError.unavailable("no socket")), variant: .beta) == .notRunning)
        #expect(HostStatus(.failure(LocalTierError.refused("nope")), variant: .beta) == .failed("nope"))
        #expect(HostStatus(.success(Self.report(variant: "prod")), variant: .beta)
            == .failed("the socket is served by prod, not beta"))
        #expect(HostStatus.notRunning.summary == "Not running" && HostStatus.notRunning.webURL == nil)
    }

    @Test func limitsAndPermissions() {
        let rows = LimitRows.rows(Self.report().limits)
        #expect(rows.first?.value == "3 of 128" && rows.count == 6)
        #expect(DevicePermissionOption.all.map(\.name) == ["controlOwn", "observeOthers", "observeLocal", "mcp", "logs"])
        #expect(DevicePermissionOption.title("logs") == "Read this Mac's logs")
        #expect(DevicePermissionOption.toggled(["controlOwn"], "mcp", on: true) == ["controlOwn", "mcp"])
        #expect(DevicePermissionOption.toggled(["controlOwn", "mcp"], "controlOwn", on: false) == ["mcp"])
        #expect(DevicePermissionOption.toggled(["controlOwn"], "nonsense", on: true) == ["controlOwn"])
    }
}

@Suite struct DataMigrationTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "belfry-migration-\(UUID().uuidString)")
    var legacy: URL { root.appending(path: "Belfry") }
    var destination: URL { root.appending(path: "co.sstools.Belfry") }

    func write(_ name: String, in folder: URL, _ text: String = "x") throws {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func movesTheDataOnceAndLeavesBinariesAndSocketBehind() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["passkeys.json", "device.key", "paired-devices.json", "bin/belfry-host", "run/belfry.sock"] {
            try write(name, in: legacy, name)
        }
        let migration = DataMigration(legacy: legacy, destination: destination)
        #expect(migration.state == .needed)
        #expect(migration.movable == ["device.key", "paired-devices.json", "passkeys.json"])
        #expect(try migration.run() == ["device.key", "paired-devices.json", "passkeys.json"])
        #expect(try String(contentsOf: destination.appending(path: "device.key"), encoding: .utf8) == "device.key")
        #expect(FileManager.default.fileExists(atPath: destination.appending(path: DataMigration.marker).path))
        #expect(!FileManager.default.fileExists(atPath: legacy.appending(path: "passkeys.json").path))
        #expect(FileManager.default.fileExists(atPath: legacy.appending(path: "bin/belfry-host").path))
        #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "bin").path))
        let mode = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(migration.state == .done)
        // A file that shows up in the old folder later doesn't move again.
        try write("passkeys.json", in: legacy, "later")
        #expect(try migration.run().isEmpty)
        #expect(try String(contentsOf: destination.appending(path: "passkeys.json"), encoding: .utf8) == "passkeys.json")
    }

    @Test func nothingToMoveWithoutALegacyFolderOrData() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let migration = DataMigration(legacy: legacy, destination: destination)
        #expect(migration.state == .notNeeded)
        try write("bin/belfry", in: legacy)
        #expect(migration.state == .notNeeded)
        #expect(try migration.run().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func refusesToOverwriteTheAppsOwnData() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("passkeys.json", in: legacy, "old")
        try write("passkeys.json", in: destination, "new")
        try write("run/belfry.sock", in: destination)
        let migration = DataMigration(legacy: legacy, destination: destination)
        #expect(migration.state == .conflict(["passkeys.json"]))
        #expect(throws: DataMigration.Error.conflict(["passkeys.json"])) { try migration.run() }
        #expect(try String(contentsOf: destination.appending(path: "passkeys.json"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: legacy.appending(path: "passkeys.json"), encoding: .utf8) == "old")
    }
}

final class FakeAgentService: AgentService, @unchecked Sendable {
    private let state = Mutex<(registration: AgentRegistration, calls: [String], fail: Bool)>((.notRegistered, [], false))

    var registration: AgentRegistration { state.withLock { $0.registration } }
    var calls: [String] { state.withLock { $0.calls } }
    func failNext() { state.withLock { $0.fail = true } }

    func register() throws {
        try state.withLock {
            $0.calls.append("register")
            if $0.fail { $0.fail = false; throw LocalTierError.failed("denied") }
            $0.registration = .requiresApproval
        }
    }

    func unregister() async throws {
        state.withLock {
            $0.calls.append("unregister")
            $0.registration = .notRegistered
        }
    }
}

final class FakeLegacyAgent: LegacyAgent, @unchecked Sendable {
    private let state = Mutex<(installed: Bool, removed: Int)>((true, 0))
    var isInstalled: Bool { state.withLock { $0.installed } }
    var removed: Int { state.withLock { $0.removed } }

    func remove() async throws {
        state.withLock { $0.installed = false; $0.removed += 1 }
    }
}

@MainActor @Suite struct AgentManagerTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "belfry-agent-\(UUID().uuidString)")

    func prodManager(service: FakeAgentService, legacy: FakeLegacyAgent) throws -> (AgentManager, DataMigration) {
        let layout = BelfryAppLayout(variant: .prod, home: root)
        try FileManager.default.createDirectory(at: try #require(layout.legacyDataFolder), withIntermediateDirectories: true)
        try Data("k".utf8).write(to: try #require(layout.legacyDataFolder).appending(path: "device.key"))
        let migration = try #require(DataMigration(layout: layout))
        return (AgentManager(layout: layout, service: service, legacy: legacy, migration: migration), migration)
    }

    @Test func prodInstallRemovesTheLegacyAgentMigratesThenRegisters() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let service = FakeAgentService(), legacy = FakeLegacyAgent()
        let (manager, migration) = try prodManager(service: service, legacy: legacy)
        #expect(manager.installPlan(legacyTerminals: 2) == [
            .removeLegacyAgent(label: "co.sstools.belfry-host", runningTerminals: 2), .migrateData(["device.key"]), .register,
        ])
        await manager.install(removingLegacyAgent: true)
        #expect(legacy.removed == 1 && migration.state == .done)
        #expect(service.calls == ["register"])
        #expect(manager.registration == .requiresApproval && manager.isInstalled && manager.lastError == nil)
        #expect(manager.installPlan() == [.register])
    }

    @Test func prodInstallStopsWhenTheLegacyAgentMayNotBeRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let service = FakeAgentService(), legacy = FakeLegacyAgent()
        let (manager, migration) = try prodManager(service: service, legacy: legacy)
        await manager.install(removingLegacyAgent: false)
        #expect(legacy.removed == 0 && migration.state == .needed && service.calls.isEmpty)
        #expect(manager.lastError != nil && !manager.isInstalled)
    }

    @Test func betaIgnoresLegacyAndMigrationAndUninstalls() async {
        let service = FakeAgentService(), legacy = FakeLegacyAgent()
        let manager = AgentManager(layout: BelfryAppLayout(variant: .beta, home: root), service: service, legacy: legacy,
                                   migration: nil)
        #expect(manager.installPlan() == [.register])
        await manager.install(removingLegacyAgent: false)
        #expect(legacy.removed == 0 && service.calls == ["register"] && manager.isInstalled)
        await manager.uninstall()
        #expect(service.calls == ["register", "unregister"] && manager.registration == .notRegistered)
    }

    @Test func aRegisterFailureIsReported() async {
        let service = FakeAgentService()
        service.failNext()
        let manager = AgentManager(layout: BelfryAppLayout(variant: .beta, home: root), service: service, legacy: nil, migration: nil)
        await manager.install(removingLegacyAgent: false)
        #expect(manager.lastError == "failed(\"denied\")" && manager.registration == .notRegistered)
    }
}

final class MemoryHandoffStore: UpdateHandoff.Store, @unchecked Sendable {
    private let value: Mutex<String?>
    init(_ build: String?) { value = Mutex(build) }
    var lastBuild: String? { value.withLock { $0 } }
    func setLastBuild(_ build: String) { value.withLock { $0 = build } }
}

/// Answers only the hand-off; counts calls.
final class HandoffOnlyClient: LocalTierClient {
    let calls = Mutex(0)
    let refuse: Bool
    init(refuse: Bool) { self.refuse = refuse }

    func handoff(_ request: LocalHandoffRequest) async throws -> LocalHandoffResponse {
        calls.withLock { $0 += 1 }
        if refuse { throw LocalTierError.refused("can't adopt") }
        return LocalHandoffResponse(pid: 7, executable: "/x", running: 2, startedAt: Date(), handoffs: 0)
    }

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] { throw LocalTierError.failed("") }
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

@Suite struct UpdateHandoffTests {
    @Test func decides() {
        #expect(UpdateHandoff.decide(currentBuild: "2", lastBuild: nil, agentEnabled: true, hostRunning: true) == .record)
        #expect(UpdateHandoff.decide(currentBuild: "2", lastBuild: "2", agentEnabled: true, hostRunning: true) == .nothing)
        #expect(UpdateHandoff.decide(currentBuild: "2", lastBuild: "1", agentEnabled: true, hostRunning: true) == .handOff)
        #expect(UpdateHandoff.decide(currentBuild: "2", lastBuild: "1", agentEnabled: false, hostRunning: true) == .nothing)
        #expect(UpdateHandoff.decide(currentBuild: "2", lastBuild: "1", agentEnabled: true, hostRunning: false) == .nothing)
    }

    @Test func handsOffAfterAnUpdateAndRecordsIt() async {
        let store = MemoryHandoffStore("1"), client = HandoffOnlyClient(refuse: false)
        let handoff = UpdateHandoff(currentBuild: "2", store: store)
        #expect(await handoff.run(client: client, agentEnabled: true, hostRunning: true) == .handOff)
        #expect(client.calls.withLock { $0 } == 1 && store.lastBuild == "2")
        #expect(await handoff.run(client: client, agentEnabled: true, hostRunning: true) == .nothing)
        #expect(client.calls.withLock { $0 } == 1)
    }

    @Test func aRefusedHandoffIsTriedAgainNextLaunch() async {
        let store = MemoryHandoffStore("1"), client = HandoffOnlyClient(refuse: true)
        let handoff = UpdateHandoff(currentBuild: "2", store: store)
        #expect(await handoff.run(client: client, agentEnabled: true, hostRunning: true) == .handOff)
        #expect(store.lastBuild == "1")
    }

    @Test func sparkleNeedsAnHTTPSFeedAndAKey() {
        #expect(!SparkleSettings.isConfigured(info: [:]))
        #expect(!SparkleSettings.isConfigured(info: ["SUFeedURL": "", "SUPublicEDKey": ""]))
        #expect(!SparkleSettings.isConfigured(info: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": ""]))
        #expect(!SparkleSettings.isConfigured(info: ["SUFeedURL": "http://example.com/appcast.xml", "SUPublicEDKey": "k"]))
        #expect(SparkleSettings.isConfigured(info: ["SUFeedURL": "https://example.com/appcast.xml", "SUPublicEDKey": "k"]))
    }

    @Test func firstLaunchOnlyRecords() async {
        let store = MemoryHandoffStore(nil), client = HandoffOnlyClient(refuse: false)
        #expect(await UpdateHandoff(currentBuild: "5", store: store).run(client: client, agentEnabled: true, hostRunning: true) == .record)
        #expect(store.lastBuild == "5" && client.calls.withLock { $0 } == 0)
    }
}
