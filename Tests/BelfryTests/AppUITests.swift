// AppUITests.swift

@testable import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import Foundation
import Synchronization
import Testing

@Suite struct ServerOriginTests {
    @Test func readsLaunchctlPrint() {
        let output = """
        gui/501/co.sstools.Belfry.beta.host = {
        \tactive count = 1
        \tstate = running
        \tprogram = /Applications/Belfry Beta.app/Contents/Helpers/belfry-host-beta
        \tpid = 4242
        \tendpoints = {
        \t\tpid = 1
        \t}
        }
        """
        #expect(LaunchdJob(launchctlStatus: 0, output: output) == .loaded(pid: 4242))
        #expect(LaunchdJob(launchctlStatus: 0, output: "gui/501/x = {\n\tstate = not running\n\t\tpid = 7\n}") == .loaded(pid: nil))
        #expect(LaunchdJob(launchctlStatus: 113, output: "Could not find service") == .notLoaded)
        #expect(LaunchdJob(launchctlStatus: 5, output: "") == .unknown)
    }

    @Test func decidesWhoStartedTheServer() {
        #expect(ServerOrigin.decide(serverPID: 10, agent: .loaded(pid: 10), legacy: nil) == .loginItem)
        #expect(ServerOrigin.decide(serverPID: 10, agent: .notLoaded, legacy: .loaded(pid: 10)) == .legacyAgent)
        // The mini's case: no agent loaded, a server answers.
        #expect(ServerOrigin.decide(serverPID: 70072, agent: .notLoaded, legacy: nil) == .byHand)
        // The agent is loaded but its copy can't bind (or is between retries): the answering pid is someone else's.
        #expect(ServerOrigin.decide(serverPID: 10, agent: .loaded(pid: nil), legacy: nil) == .byHand)
        #expect(ServerOrigin.decide(serverPID: 10, agent: .loaded(pid: 11), legacy: .notLoaded) == .byHand)
        // Never guess "by hand" when launchd couldn't be asked.
        #expect(ServerOrigin.decide(serverPID: 10, agent: .unknown, legacy: nil) == .unknown)
        #expect(ServerOrigin.decide(serverPID: 10, agent: .notLoaded, legacy: .unknown) == .unknown)
    }

    @Test func confirmationNamesTheShells() {
        #expect(HandStartedServer(pid: 1, runningTerminals: 3).confirmationTitle
            == "Stop the running server (ends 3 running shells) and start it at login?")
        #expect(HandStartedServer(pid: 1, runningTerminals: 1).confirmationTitle
            == "Stop the running server (ends 1 running shell) and start it at login?")
    }
}

final class FakeServer: ServerStopper, ServerProbe, @unchecked Sendable {
    /// `stopsAfter` probes after SIGTERM the server stops answering; nil never.
    private let state = Mutex<(pid: Int32?, stopped: [Int32], probesLeft: Int?)>((nil, [], nil))

    init(pid: Int32?, stopsAfter probes: Int?) {
        state.withLock { $0 = (pid, [], probes) }
    }

    var stopped: [Int32] { state.withLock { $0.stopped } }

    func stop(pid: Int32) throws {
        state.withLock { $0.stopped.append(pid) }
    }

    func runningPID() async -> Int32? {
        state.withLock {
            guard !$0.stopped.isEmpty, let left = $0.probesLeft else { return $0.pid }
            if left <= 0 { $0.pid = nil } else { $0.probesLeft = left - 1 }
            return $0.pid
        }
    }
}

@MainActor @Suite struct HandStartedInstallTests {
    let layout = BelfryAppLayout(variant: .beta, home: URL(fileURLWithPath: "/nonexistent"))

    func manager(_ service: FakeAgentService, _ server: FakeServer) -> AgentManager {
        AgentManager(layout: layout, service: service, legacy: nil, migration: nil, stopper: server, probe: server, pause: { _ in })
    }

    @Test func stopsTheHandStartedServerThenRegisters() async {
        let service = FakeAgentService(), server = FakeServer(pid: 70072, stopsAfter: 3)
        let manager = manager(service, server)
        let running = HandStartedServer(pid: 70072, runningTerminals: 2)
        #expect(manager.installPlan(handStarted: running) == [.stopHandStartedServer(running), .register])
        await manager.install(removingLegacyAgent: false, stoppingHandStarted: running)
        #expect(server.stopped == [70072])
        #expect(service.calls == ["register"] && manager.lastError == nil)
    }

    @Test func doesNotRegisterWhileItStillAnswers() async {
        let service = FakeAgentService(), server = FakeServer(pid: 70072, stopsAfter: nil)
        let manager = manager(service, server)
        await manager.install(removingLegacyAgent: false, stoppingHandStarted: HandStartedServer(pid: 70072, runningTerminals: 0))
        #expect(server.stopped == [70072])
        #expect(service.calls.isEmpty && manager.lastError?.contains("still answering") == true)
    }

    @Test func signalsNothingWhenAnotherServerNowAnswers() async {
        let service = FakeAgentService(), server = FakeServer(pid: 99, stopsAfter: 0)
        let manager = manager(service, server)
        await manager.install(removingLegacyAgent: false, stoppingHandStarted: HandStartedServer(pid: 70072, runningTerminals: 0))
        #expect(server.stopped.isEmpty && service.calls.isEmpty && manager.lastError != nil)
    }

    @Test func withoutAStopperNothingIsSignalled() async {
        let service = FakeAgentService()
        let manager = AgentManager(layout: layout, service: service, legacy: nil, migration: nil)
        await manager.install(removingLegacyAgent: false, stoppingHandStarted: HandStartedServer(pid: 1, runningTerminals: 0))
        #expect(service.calls.isEmpty && manager.lastError != nil)
    }
}

@Suite struct MenuBarIconTests {
    @Test func mapsTheHostsState() {
        let running = MenuBarIcon(status: .running(HostStatusTests.report()), variant: .beta)
        #expect(running.symbol == "apple.terminal.on.rectangle.fill" && running.badge == nil)
        #expect(running.accessibilityLabel == "Belfry Beta: running")

        let pairing = MenuBarIcon(status: .running(HostStatusTests.report(waiting: 1)), variant: .prod)
        #expect(pairing.badge == .pairing && pairing.badgeSymbol == "circle.fill")
        #expect(pairing.accessibilityLabel == "Belfry: running, pairing open")

        for status in [HostStatus.notRunning, .failed("x")] {
            let stopped = MenuBarIcon(status: status, variant: .prod)
            #expect(stopped.symbol == "apple.terminal.on.rectangle" && stopped.badge == .stopped)
        }
        #expect(MenuBarIcon(status: .unknown, variant: .prod).badge == nil)
    }
}

@Suite struct StatusRowsTests {
    @Test func describesARunningHandStartedHost() {
        var report = HostStatusTests.report(variant: "beta", running: 3)
        report.terminals.runningByPurpose = ["user": 2, "agent": 1]
        report.devices = [.init(name: "MacBook", pinPrefix: "ab", permissions: [], pairedAt: .distantPast)]
        report.pairing = .init(open: true, expiresAt: Date(timeIntervalSince1970: 125), waiting: 1)
        let rows = StatusRows(status: .running(report), origin: .byHand, variant: .beta, now: Date(timeIntervalSince1970: 0))
        #expect(rows.headline == "belfry-host-beta is running")
        let values = Dictionary(uniqueKeysWithValues: rows.rows.map { ($0.label, $0.value) })
        #expect(values["Started"]?.hasPrefix("by hand, ") == true)
        #expect(values["Process"] == "pid 42, version \(BelfryVersion.string)")
        #expect(values["Ports"] == "web 127.0.0.1:7621 · tailnet 7620 · device API 7622")
        #expect(values["Paired devices"] == "1 device")
        #expect(values["Terminals"] == "3 running (1 agent, 2 user), 1 ended")
        #expect(values["Pairing"] == "open, 2:05 left · 1 request waiting")
    }

    @Test func listsDataSubscriptionsPerDeviceWithoutParams() {
        var report = HostStatusTests.report()
        let at = Date(timeIntervalSince1970: 0)
        report.devices = [
            .init(name: "MacBook", pinPrefix: "ab", permissions: [], pairedAt: at, dataConnections: [
                .init(connectedAt: at, subscriptions: [.init(channel: 1, service: "host", version: 1, topic: "host", paused: false)]),
                .init(connectedAt: at, subscriptions: [.init(channel: 2, service: "git", version: 1, topic: "status", paused: true)]),
            ]),
            .init(name: "iPad", pinPrefix: "cd", permissions: [], pairedAt: at, dataConnections: []),
            .init(name: "Name", pinPrefix: "ef", permissions: [], pairedAt: at, dataConnections: [.init(connectedAt: at, subscriptions: [])]),
        ]
        let rows = StatusRows(status: .running(report), origin: nil, variant: .prod).rows
        let data = Array(rows.drop { $0.label != "Data" })
        #expect(data == [
            .init("Data", "3 connections · 2 subscriptions (1 live, 1 paused)"),
            .init("MacBook", "host/1 host · live\ngit/1 status · paused"),
            .init("Name", "connected, no subscriptions"),
        ])

        report.devices = [.init(name: "MacBook", pinPrefix: "ab", permissions: [], pairedAt: at, dataConnections: [])]
        #expect(StatusRows(status: .running(report), origin: nil, variant: .prod).rows.last == .init("Data", "0 connections"))
        report.devices?[0].dataConnections = nil
        #expect(!StatusRows(status: .running(report), origin: nil, variant: .prod).rows.contains { $0.label == "Data" })
    }

    @Test func describesOtherStates() {
        #expect(StatusRows(status: .notRunning, origin: nil, variant: .prod).headline == "belfry-host isn't running")
        #expect(StatusRows(status: .failed("nope"), origin: nil, variant: .prod).rows == [.init("Error", "nope")])
        let report = HostStatusTests.report(api: nil, running: 0)
        let rows = StatusRows(status: .running(report), origin: nil, variant: .prod).rows
        #expect(rows.first == .init("Started", "checking…"))
        #expect(rows.contains(.init("Ports", "web 127.0.0.1:7621 · tailnet 7620 · device API off")))
        #expect(rows.contains(.init("Terminals", "0 running, 1 ended")))
        #expect(!rows.contains { $0.label == "Pairing" })
    }
}

@Suite struct PairingDisplayTests {
    @Test func groupsTheCode() {
        #expect(PairingDisplay.code("123456") == "123 456")
        #expect(PairingDisplay.code("012345") == "012 345")
        #expect(PairingDisplay.code("12345") == "12345")
        #expect(PairingDisplay.code("12a456") == "12a456")
    }

    @Test func showsTimeLeft() {
        let now = Date(timeIntervalSince1970: 1000)
        #expect(PairingDisplay.remaining(until: now.addingTimeInterval(245), now: now) == "4:05 left")
        #expect(PairingDisplay.remaining(until: now.addingTimeInterval(0.2), now: now) == "0:01 left")
        #expect(PairingDisplay.remaining(until: now.addingTimeInterval(-5), now: now) == "0:00 left")
    }

    @Test func decidesThePollingStep() {
        let request = LocalPairingRequest(id: "r1", deviceName: "MacBook", keyHash: "ab", code: "123456")
        let open = LocalPairingState(open: true, expiresAt: .distantFuture, requests: [request])
        let closed = LocalPairingState(open: false)
        #expect(PairingDisplay.next(after: closed, mayOpen: true, awaitingApproval: false) == .open)
        #expect(PairingDisplay.next(after: closed, mayOpen: false, awaitingApproval: false) == .pause(PairingDisplay.closedPause))
        // Already open (say, from the CLI): never reopened, which would cancel its requests.
        #expect(PairingDisplay.next(after: open, mayOpen: true, awaitingApproval: false) == .waitForChange(known: ["r1", "pin:"]))
        #expect(PairingDisplay.next(after: open, mayOpen: false, awaitingApproval: true) == .pause(PairingDisplay.awaitingPause))
    }

    @Test func closesOnlyAWindowTheAppOpened() {
        #expect(PairingDisplay.closesServerWindow(openedByApp: true, awaitingApproval: false))
        #expect(!PairingDisplay.closesServerWindow(openedByApp: false, awaitingApproval: false))
        #expect(!PairingDisplay.closesServerWindow(openedByApp: true, awaitingApproval: true))
        #expect(PairingDisplay.approvedNotice("MacBook", paired: true) == "Paired MacBook.")
    }
}

@Suite struct UICheckTests {
    @Test func parsesAndJudges() {
        #expect(UICheck(arguments: ["Belfry", "--ui-check", "pairing"])?.window == .pairing)
        #expect(UICheck(arguments: ["Belfry", "--ui-check", "nope"]) == nil)
        #expect(UICheck(arguments: ["Belfry", "--ui-check"]) == nil && UICheck.requested(["--ui-check"]))
        #expect(UICheck(arguments: ["Belfry"]) == nil && !UICheck.requested(["Belfry"]))
        let pass = UICheck.Result(active: true, key: true, front: true)
        #expect(pass.line == "active=true key=true front=true" && pass.exitStatus == 0)
        #expect(UICheck.Result(active: false, key: true, front: false).exitStatus == 1)
    }
}
