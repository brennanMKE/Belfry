// LimitSettingsTests.swift

#if os(macOS)
import BelfryAppKit
@testable import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Darwin
import Foundation
import os
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct TerminalLimitSettingTests {
    let book = ClientIdentity(deviceName: "book", keyHash: String(repeating: "a", count: 64))

    func create(_ limiter: TerminalLimiter, _ provider: any PTYProvider) async throws -> CreatedTerminal {
        try await limiter.create(.interactive, for: book, in: provider) {
            try await provider.create(CreateTerminalRequest(), for: book)
        }
    }

    @Test func theDefaultIs64() {
        #expect(TerminalLimits().activePerCreator == 64)
        #expect(TerminalLimits.defaultActivePerCreator == 64)
        #expect(TerminalLimits().activeServer == 128 && TerminalLimits().agentPerCreator == 16)
        #expect(TerminalLimits().activePerCreatorRange == 1...128)
    }

    @Test func changesApplyToTheNextCreateAndLoweringEndsNothing() async throws {
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 3, server: 10))
        for _ in 0..<3 { _ = try await create(limiter, provider) }
        #expect(await limitRefusal { _ = try await create(limiter, provider) }?.scope == .device)

        try limiter.setActivePerCreator(4)
        let fourth = try await create(limiter, provider)
        #expect(fourth.usage?.activeLimit == 4 && fourth.usage?.active == 4)

        try limiter.setActivePerCreator(2)
        #expect(await provider.terminals().count(where: { $0.state == .running }) == 4)
        let refusal = await limitRefusal { _ = try await create(limiter, provider) }
        #expect(refusal?.limitAndActive ?? (0, 0) == (2, 4))
    }

    @Test func outOfBoundsValuesAndFailedSavesChangeNothing() throws {
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 3, server: 10))
        for value in [0, -1, 11] {
            #expect(throws: PTYProviderError.self) { try limiter.setActivePerCreator(value) }
        }
        struct Full: Error {}
        #expect(throws: Full.self) { try limiter.setActivePerCreator(5) { _ in throw Full() } }
        #expect(limiter.limits.activePerCreator == 3)
        let saved = Mutex<[Int]>([])
        try limiter.setActivePerCreator(10) { limits in saved.withLock { $0.append(limits.activePerCreator) } }
        #expect(saved.withLock { $0 } == [10] && limiter.limits.activePerCreator == 10)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LimitsRouteTests {
    final class Saved: Sendable {
        let values = Mutex<[Int]>([])
        func save(_ limits: TerminalLimits) { values.withLock { $0.append(limits.activePerCreator) } }
        var all: [Int] { values.withLock { $0 } }
    }

    @Test func theCLIShowsAndChangesRunningTerminalsPerDevice() async throws {
        let saved = Saved()
        let server = try await LocalSocketServer.start(provider: EchoProvider(), saveLimits: { saved.save($0) })
        let cli = AdminCLI(socket: server.path)
        let reader = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")

        let shown = await cli.run(["limits"])
        #expect(shown.exitCode == .ok, "\(shown.stderr)")
        #expect(shown.stdout == "running terminals per device: 64 (default; 1 to 128)\nagent terminals per device: 16\n"
            + "running terminals on the server: 128\n")

        let set = await cli.run(["limits", "per-device", "96", "--json"])
        #expect(set.exitCode == .ok, "\(set.stderr)")
        let decoded = try BelfryJSON.decoder().decode(LocalTerminalLimits.self, from: Data(set.stdout.utf8))
        #expect(decoded == LocalTerminalLimits(activePerCreator: 96, activePerCreatorDefault: 64, activePerCreatorMin: 1,
                                               activePerCreatorMax: 128, agentPerCreator: 16, activeServer: 128))
        #expect(try await reader.terminalLimits().activePerCreator == 96)
        #expect(await cli.run(["limits", "show"]).stdout.hasPrefix("running terminals per device: 96 (default 64; 1 to 128)"))

        let reset = await cli.run(["limits", "per-device", "default"])
        #expect(reset.exitCode == .ok && reset.stdout.hasPrefix("running terminals per device: 64 (default;"))
        #expect(saved.all == [96, 64])

        for bad in ["0", "129"] {
            let refused = await cli.run(["limits", "per-device", bad])
            #expect(refused.exitCode != .ok && refused.stderr.contains("1 to 128"), "\(refused.stderr)")
        }
        #expect(await cli.run(["limits", "per-device", "many"]).exitCode != .ok)
        #expect(await cli.run(["limits", "nonsense"]).exitCode != .ok)
        #expect(saved.all == [96, 64])
        #expect(try await reader.terminalLimits().activePerCreator == 64)
        try await server.stop()
    }

    @Test func outOfBoundsIsInvalidRequest() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider())
        let admin = UnixSocketLocalTierClient(socketPath: server.path, client: BelfryLocalAdmin.client)
        await #expect(throws: LocalTierError.invalid("running terminals per device is 1 to 128")) {
            _ = try await admin.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: 200))
        }
        #expect(try await admin.setTerminalLimits(LocalTerminalLimitsRequest()).activePerCreator == 64)
        try await server.stop()
    }

    @Test func onlyAPersonMayChangeItAndAnyoneMayRead() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)

        let script = await AdminCLI(socket: server.path, interactive: false).run(["limits", "per-device", "80"])
        #expect(script.exitCode == .failed && script.stderr.contains("needs a person"))
        #expect(await AdminCLI(socket: server.path, interactive: false).run(["limits"]).exitCode == .ok)

        let kolo = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")
        #expect(try await kolo.terminalLimits().activePerCreator == 64)
        do {
            _ = try await kolo.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: 80))
            Issue.record("a non-admin client changed the limits")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("belfry limits"))
        }

        let admin = UnixSocketLocalTierClient(socketPath: server.path, client: BelfryLocalAdmin.client)
        let agent = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], purpose: .agent), for: .local("kolo"))
        await provider.setPID(agent.id, getppid())
        do {
            _ = try await admin.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: 80))
            Issue.record("a process inside an agent terminal changed the limits")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("inside agent terminal \(agent.id)"))
        }
        #expect(try await kolo.terminalLimits().activePerCreator == 64)
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct HostLimitSettingsTests {
    let logger = Logger(subsystem: "co.sstools.Belfry.tests", category: "limits")

    @Test func theHostKeepsAChangeInItsDataFolderAndReadsItAtStart() async throws {
        try await RunningHost.with { running in
            let socket = running.host.configuration.socketPath
            let admin = UnixSocketLocalTierClient(socketPath: socket, client: BelfryLocalAdmin.client)
            #expect(try await admin.terminalLimits().activePerCreator == 64)
            #expect(try await admin.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: 100)).activePerCreator == 100)
            #expect(running.host.limiter.limits.activePerCreator == 100)
            #expect(try await admin.serverStatus().limits.activePerCreator == 100)

            let url = HostLimitSettings.url(in: URL(fileURLWithPath: running.folder))
            #expect(try HostLimitSettings.load(from: url) == HostLimitSettings(activePerCreator: 100))
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)

            let next = try BelfryHost(configuration: RunningHost.configuration(folder: running.folder))
            #expect(next.limiter.limits.activePerCreator == 100)

            _ = try await admin.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: 64))
            #expect(try HostLimitSettings.load(from: url) == HostLimitSettings())
        }
    }

    @Test func aBadFileKeepsTheDefault() throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let data = URL(fileURLWithPath: folder)
        let url = HostLimitSettings.url(in: data)

        try Data(#"{"activePerCreator": 500}"#.utf8).write(to: url)
        #expect(HostLimitSettings.effective(TerminalLimits(), data: data, logger: logger).activePerCreator == 64)
        try Data("not json".utf8).write(to: url)
        #expect(HostLimitSettings.effective(TerminalLimits(), data: data, logger: logger).activePerCreator == 64)
        try Data(#"{"activePerCreator": 12, "later": true}"#.utf8).write(to: url)
        #expect(HostLimitSettings.effective(TerminalLimits(), data: data, logger: logger).activePerCreator == 12)
        try FileManager.default.removeItem(at: url)
        #expect(HostLimitSettings.effective(TerminalLimits(), data: data, logger: logger).activePerCreator == 64)
    }

    @Test func settingsShowItAsAField() {
        let limits = StatusFixtures.report().limits
        #expect(LimitRows.rows(limits).contains { $0.label == LimitRows.activePerCreatorLabel })
        let editing = LimitRows.rows(limits, editingActivePerCreator: true)
        #expect(editing.count == 5 && !editing.contains { $0.label == LimitRows.activePerCreatorLabel })
        let editable = LocalTerminalLimits(activePerCreator: 64, activePerCreatorDefault: 64, activePerCreatorMin: 1,
                                           activePerCreatorMax: 128, agentPerCreator: 16, activeServer: 128)
        #expect(LimitRows.canSet(96, editable) && !LimitRows.canSet(64, editable))
        #expect(!LimitRows.canSet(0, editable) && !LimitRows.canSet(129, editable))
        #expect(LimitRows.activePerCreatorNote(editable).contains("1 to 128, default 64"))
    }
}
#endif
