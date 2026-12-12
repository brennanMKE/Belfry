// ServerControlTests.swift

@testable import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import Foundation
import Synchronization
import Testing

/// A server, its launchd job and its signal, all in memory: answers status while `pid` is set,
/// stops answering on SIGTERM when `stopsOnSignal`, starts answering as `startsAs` on kickstart.
final class FakeHost: LocalTierClient, ServerStopper, LaunchdControl, AppOpener, @unchecked Sendable {
    struct State {
        var pid: Int32?
        var running = 0
        var terminals: [TerminalInfo] = []
        var job: LaunchdJob = .notLoaded
        var legacyJob: LaunchdJob = .notLoaded
        var stopsOnSignal = true
        var startsAs: Int32?
        var signalled: [Int32] = []
        var kickstarted: [String] = []
        var opened: [(URL, String)] = []
        var installed = true
    }

    let state: Mutex<State>

    init(_ state: State) {
        self.state = Mutex(state)
    }

    var signalled: [Int32] { state.withLock { $0.signalled } }
    var kickstarted: [String] { state.withLock { $0.kickstarted } }
    var opened: [(URL, String)] { state.withLock { $0.opened } }

    func serverStatus() async throws -> BelfryStatusReport {
        let (pid, running) = state.withLock { ($0.pid, $0.running) }
        guard let pid else { throw LocalTierError.unavailable("nothing answers") }
        var report = HostStatusTests.report(variant: "beta", running: running)
        report.pid = pid
        return report
    }

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] { state.withLock { $0.terminals } }

    func stop(pid: Int32) throws {
        state.withLock {
            $0.signalled.append(pid)
            if $0.stopsOnSignal, $0.pid == pid { $0.pid = nil }
        }
    }

    func job(label: String) async -> LaunchdJob {
        state.withLock { label == "co.sstools.belfry-host" ? $0.legacyJob : $0.job }
    }

    func kickstart(label: String) async throws {
        state.withLock {
            $0.kickstarted.append(label)
            $0.pid = $0.startsAs
        }
    }

    func open(_ url: URL, bundleIdentifier: String) async throws {
        try state.withLock {
            guard $0.installed else { throw AppOpenerError.notInstalled }
            $0.opened.append((url, bundleIdentifier))
        }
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

    /// Runs the CLI against this host. `answers` are the lines typed at a prompt.
    func run(_ arguments: [String], variant: BelfryVariant = .beta, interactive: Bool = false, answers: [String] = [],
             env: [String: String] = [:], lineage: [Int32] = [1000, 999]) async -> (CLIOutput, String) {
        let typed = Mutex(answers), written = Mutex("")
        let context = CLIContext(environment: env, variant: variant, sleep: { _ in }, connect: { _, _ in self },
                                 isInteractive: { interactive },
                                 write: { text in written.withLock { $0 += text } },
                                 readLine: { typed.withLock { $0.isEmpty ? nil : $0.removeFirst() } },
                                 launchd: self, stopper: self, appOpener: self, lineage: { lineage })
        let output = await BelfryCLI.run(arguments, context: context)
        return (output, written.withLock { $0 })
    }

    static func agent(id: String, pid: Int32, purpose: TerminalPurpose = .agent) -> TerminalInfo {
        TerminalInfo(id: id, title: "claude", pid: pid, createdAt: Date(), columns: 80, rows: 24, purpose: purpose)
    }
}

@Suite struct ServerStopVerbTests {
    @Test func stopsWithYesWithoutATerminal() async {
        let host = FakeHost(.init(pid: 4242, running: 2))
        let (output, prompt) = await host.run(["server", "stop", "--yes"])
        #expect(output.exitCode == .ok, "\(output.stderr)")
        #expect(output.stdout == "stopped belfry-host-beta (pid 4242), ending 2 shells\n")
        #expect(host.signalled == [4242] && prompt.isEmpty)
    }

    @Test func refusesWithoutATerminalAndWithoutYes() async {
        let host = FakeHost(.init(pid: 4242, running: 0))
        let (output, _) = await host.run(["server", "stop"])
        #expect(output.exitCode == .failed && output.stderr.contains("pass --yes"), "\(output.stderr)")
        #expect(host.signalled.isEmpty)
    }

    @Test func asksOnATerminalWhenShellsRun() async {
        let host = FakeHost(.init(pid: 4242, running: 3))
        let (declined, prompt) = await host.run(["server", "stop"], interactive: true, answers: ["n"])
        #expect(prompt == "Stop the server? 3 running shells will end. [y/N] ")
        #expect(declined.exitCode == .failed && declined.stderr.contains("not stopped") && host.signalled.isEmpty)

        let (accepted, _) = await host.run(["server", "stop"], interactive: true, answers: ["y"])
        #expect(accepted.exitCode == .ok && host.signalled == [4242], "\(accepted.stderr)")
    }

    @Test func stopsAtOnceOnATerminalWhenNoShellsRun() async {
        let host = FakeHost(.init(pid: 4242, running: 0))
        let (output, prompt) = await host.run(["server", "stop"], interactive: true)
        #expect(output.exitCode == .ok && prompt.isEmpty && output.stdout == "stopped belfry-host-beta (pid 4242)\n")
    }

    @Test func refusesInsideAnAgentTerminal() async {
        let byLineage = FakeHost(.init(pid: 4242, running: 1, terminals: [FakeHost.agent(id: "t3", pid: 999)]))
        let (output, _) = await byLineage.run(["server", "stop", "--yes"], interactive: true)
        #expect(output.exitCode == .failed && output.stderr.contains("inside agent terminal t3"), "\(output.stderr)")
        #expect(byLineage.signalled.isEmpty)

        let byID = FakeHost(.init(pid: 4242, terminals: [FakeHost.agent(id: "t5", pid: 1)]))
        let (named, _) = await byID.run(["server", "stop", "--yes"], env: [BelfryEnvironment.terminalID: "t5"])
        #expect(named.exitCode == .failed && byID.signalled.isEmpty)

        // An interactive (person's) terminal may stop it, as may an agent that has ended.
        var ended = FakeHost.agent(id: "t6", pid: 999)
        ended.state = .exited(code: 0)
        let person = FakeHost(.init(pid: 4242, terminals: [FakeHost.agent(id: "t7", pid: 999, purpose: .interactive), ended]))
        let (allowed, _) = await person.run(["server", "stop", "--yes"])
        #expect(allowed.exitCode == .ok && person.signalled == [4242], "\(allowed.stderr)")
    }

    @Test func refusesTheLegacyAgentsServerOnProd() async {
        let host = FakeHost(.init(pid: 4242, legacyJob: .loaded(pid: 4242)))
        let (output, _) = await host.run(["server", "stop", "--yes"], variant: .prod)
        #expect(output.exitCode == .failed && output.stderr.contains("install-agent.sh"), "\(output.stderr)")
        #expect(host.signalled.isEmpty)
    }

    @Test func reportsNothingRunningAndAServerThatKeepsAnswering() async {
        let none = FakeHost(.init(pid: nil))
        let (idle, _) = await none.run(["server", "stop", "--yes"])
        #expect(idle.exitCode == .ok && idle.stdout == "not running\n" && none.signalled.isEmpty)

        let stubborn = FakeHost(.init(pid: 4242, stopsOnSignal: false))
        let (output, _) = await stubborn.run(["server", "stop", "--yes"])
        #expect(output.exitCode == .timedOut && output.stderr.contains("still answering"), "\(output.stderr)")
        #expect(stubborn.signalled == [4242])
    }
}

@Suite struct ServerStartVerbTests {
    @Test func kickstartsTheLoginItem() async {
        let host = FakeHost(.init(pid: nil, job: .loaded(pid: nil), startsAs: 5150))
        let (output, _) = await host.run(["server", "start", "--json"])
        #expect(output.exitCode == .ok, "\(output.stderr)")
        #expect(output.stdout == "{\"pid\":5150,\"state\":\"started\"}\n")
        #expect(host.kickstarted == ["co.sstools.Belfry.beta.host"])
    }

    @Test func failsClearlyWhenTheLoginItemIsntRegistered() async {
        let host = FakeHost(.init(pid: nil, job: .notLoaded))
        let (output, _) = await host.run(["server", "start"])
        #expect(output.exitCode == .failed)
        #expect(output.stderr.contains("isn't registered") && output.stderr.contains("Belfry Beta.app")
            && output.stderr.contains("belfry-host-beta by hand"), "\(output.stderr)")
        #expect(host.kickstarted.isEmpty)
    }

    @Test func leavesARunningServerAlone() async {
        let host = FakeHost(.init(pid: 70072, job: .notLoaded))
        let (output, _) = await host.run(["server", "start"])
        #expect(output.exitCode == .ok && output.stdout == "already running (pid 70072)\n" && host.kickstarted.isEmpty)
    }

    @Test func triesNothingWhenLaunchdCantBeAsked() async {
        let host = FakeHost(.init(pid: nil, job: .unknown))
        let (output, _) = await host.run(["server", "start"])
        #expect(output.exitCode == .failed && host.kickstarted.isEmpty)
    }

    @Test func timesOutWhenTheStartedServerNeverAnswers() async {
        let host = FakeHost(.init(pid: nil, job: .loaded(pid: nil), startsAs: nil))
        let (output, _) = await host.run(["server", "start"])
        #expect(output.exitCode == .timedOut && output.stderr.contains("nothing answers"), "\(output.stderr)")
    }

    @Test func usageAndHelpNameTheVerbs() async {
        let host = FakeHost(.init(pid: nil))
        let (bad, _) = await host.run(["server", "pause"])
        #expect(bad.exitCode == .usage && bad.stderr.contains("start, stop or restart"))
        let (help, _) = await host.run(["help", "server"])
        #expect(help.stdout.contains("usage: belfry-beta server start | belfry-beta server stop [--yes]"))
        let (capabilities, _) = await host.run(["capabilities"])
        #expect(capabilities.stdout.contains("\nserver ") && capabilities.stdout.contains("\napp "))
    }
}

@Suite struct AppOpenVerbTests {
    @Test func opensTheVariantsAppByItsScheme() async {
        let host = FakeHost(.init(pid: nil))
        let (status, _) = await host.run(["app", "open"])
        #expect(status.exitCode == .ok, "\(status.stderr)")
        let (devices, _) = await host.run(["app", "open", "--devices"], variant: .prod)
        #expect(devices.exitCode == .ok)
        let (pairing, _) = await host.run(["app", "open", "--pairing"], interactive: true)
        #expect(pairing.exitCode == .ok, "\(pairing.stderr)")
        #expect(host.opened.map(\.0.absoluteString)
            == ["belfry-beta://open/status", "belfry://open/devices", "belfry-beta://open/pairing"])
        #expect(host.opened.map(\.1) == ["co.sstools.Belfry.beta", "co.sstools.Belfry", "co.sstools.Belfry.beta"])
    }

    @Test func pairingNeedsAPersonOutsideAgentTerminals() async {
        let host = FakeHost(.init(pid: 4242, terminals: [FakeHost.agent(id: "t3", pid: 999)]))
        let (noTerminal, _) = await host.run(["app", "open", "--pairing"], lineage: [1000])
        #expect(noTerminal.exitCode == .failed && noTerminal.stderr.contains("needs a person"))
        let (agent, _) = await host.run(["app", "open", "--pairing"], interactive: true)
        #expect(agent.exitCode == .failed && agent.stderr.contains("inside agent terminal t3"))
        #expect(host.opened.isEmpty)
    }

    @Test func failsClearlyWhenTheAppIsntInstalled() async {
        let host = FakeHost(.init(pid: nil, installed: false))
        let (output, _) = await host.run(["app", "open"])
        #expect(output.exitCode == .notFound && output.stderr == "belfry-beta: Belfry Beta.app (co.sstools.Belfry.beta) isn't installed\n")
        let (both, _) = await host.run(["app", "open", "--pairing", "--devices"])
        #expect(both.exitCode == .usage)
    }
}

@Suite struct AppLinkTests {
    @Test func roundTripsEachWindow() {
        for window in AppLink.Window.allCases {
            let url = AppLink(window: window).url(.beta)
            #expect(AppLink(url: url, schemes: ["belfry-beta"])?.window == window)
            #expect(AppLink(url: url, schemes: ["belfry"]) == nil, "another variant's scheme")
        }
        #expect(AppLink(url: URL(string: "belfry://open")!, schemes: ["belfry"])?.window == .status)
        #expect(AppLink(url: URL(string: "BELFRY://Open/Pairing/")!, schemes: ["belfry"])?.window == .pairing)
        #expect(AppLink(url: URL(string: "belfry://open/settings")!, schemes: ["belfry"]) == nil)
        #expect(AppLink(url: URL(string: "belfry://close/status")!, schemes: ["belfry"]) == nil)
    }

    @Test func readsTheSchemesAnInfoPlistDeclares() {
        let info: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": ["Belfry-Beta"]]]]
        #expect(AppLink.schemes(info: info) == ["belfry-beta"])
        #expect(AppLink.schemes(info: [:]).isEmpty)
    }

    /// The app's Info.plist takes its scheme from the variant's xcconfig; it must be the one the
    /// CLI opens.
    @Test func theXcconfigsDeclareEachVariantsScheme() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (variant, file) in [(BelfryVariant.prod, "Prod"), (.beta, "Beta")] {
            let text = try String(contentsOf: repo.appendingPathComponent("App/Config/\(file).xcconfig"), encoding: .utf8)
            #expect(text.contains("\nBELFRY_URL_SCHEME = \(variant.urlScheme)\n"), "\(file).xcconfig")
        }
        let info = try String(contentsOf: repo.appendingPathComponent("App/Config/Info.plist"), encoding: .utf8)
        #expect(info.contains("<string>$(BELFRY_URL_SCHEME)</string>"))
    }
}

@Suite struct ServerControlDecisionTests {
    @Test func plansAStart() {
        #expect(ServerControl.startPlan(answeringPID: 7, job: .notLoaded) == .alreadyRunning(pid: 7))
        #expect(ServerControl.startPlan(answeringPID: nil, job: .loaded(pid: nil)) == .kickstart)
        #expect(ServerControl.startPlan(answeringPID: nil, job: .loaded(pid: 9)) == .kickstart)
        #expect(ServerControl.startPlan(answeringPID: nil, job: .notLoaded) == .notRegistered)
        #expect(ServerControl.startPlan(answeringPID: nil, job: .unknown) == .unknown)
        #expect(StartServerMessage.text(for: .notRegistered, registration: .requiresApproval)?.contains("Login Items") == true)
        #expect(StartServerMessage.text(for: .notRegistered, registration: .notRegistered)?.contains("Run belfry-host at login") == true)
        #expect(StartServerMessage.text(for: .kickstart, registration: .enabled) == nil)
    }

    @Test func plansAStopInTheApp() {
        #expect(StopServerPlan.decide(pid: 5, runningShells: 0, origin: .loginItem, loginItemRegistered: true, variant: .beta) == .stopNow)
        guard case .confirm(let title, let message, _) = StopServerPlan.decide(
            pid: 5, runningShells: 2, origin: .loginItem, loginItemRegistered: true, variant: .beta) else {
            Issue.record("running shells must be confirmed")
            return
        }
        #expect(title == "Stop the server? 2 running shells will end." && message.contains("pid 5"))
        guard case .confirm(let handTitle, let handMessage, _) = StopServerPlan.decide(
            pid: 70072, runningShells: 0, origin: .byHand, loginItemRegistered: true, variant: .beta) else {
            Issue.record("a hand-started server beside the login item must be confirmed")
            return
        }
        #expect(handTitle == "Stop the server started by hand?" && handMessage.contains("login item then starts"))
        #expect(StopServerPlan.decide(pid: 5, runningShells: 0, origin: .byHand, loginItemRegistered: false, variant: .beta) == .stopNow)
        guard case .refuse = StopServerPlan.decide(pid: 5, runningShells: 1, origin: .legacyAgent, loginItemRegistered: false,
                                                   variant: .prod) else {
            Issue.record("install-agent.sh's server would come back")
            return
        }
    }

    @Test func findsTheAgentTerminalTheCallerIsIn() {
        let agent = FakeHost.agent(id: "t1", pid: 50)
        #expect(ServerControl.agentTerminal(lineage: [60, 50, 40], ownID: nil, terminals: [agent])?.id == "t1")
        #expect(ServerControl.agentTerminal(lineage: [60, 40], ownID: nil, terminals: [agent]) == nil)
        #expect(ServerControl.agentTerminal(lineage: [60], ownID: "t1", terminals: [agent])?.id == "t1")
        #expect(ServerControl.agentTerminal(lineage: [50], ownID: nil, terminals: [FakeHost.agent(id: "t2", pid: 50, purpose: .interactive)]) == nil)
    }
}

/// Records what the notifier asks of Notification Center; never posts anything.
@MainActor
final class FakeNotificationCenter: PairingNotificationCenter {
    var posted: [PairingNotification] = []
    var removed: [String] = []
    var authorizationRequests = 0

    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        return true
    }

    func post(_ notification: PairingNotification) async { posted.append(notification) }
    var postedPINs: [(PINNotification, Bool)] = []
    func post(_ notification: PINNotification, silently: Bool) async { postedPINs.append((notification, silently)) }
    func remove(identifiers: [String]) { removed += identifiers }
}

final class MemoryPermissionStore: NotificationPermissionStore, @unchecked Sendable {
    let asked = Mutex(false)
    var askedForPermission: Bool { asked.withLock { $0 } }
    func setAskedForPermission() { asked.withLock { $0 = true } }
}

@MainActor @Suite struct PairingNotifierTests {
    let mac = LocalPairingRequest(id: "r1", deviceName: "Brennan's MacBook Air", keyHash: "ab12", code: "123456")
    let phone = LocalPairingRequest(id: "r2", deviceName: "iPhone", keyHash: "cd34", code: "654321")

    @Test func notifiesEachRequestOnceWhileTheWindowIsntInFront() async {
        let center = FakeNotificationCenter()
        let notifier = PairingNotifier(center: center, permission: MemoryPermissionStore(), variant: .beta)
        await notifier.update(requests: [mac], windowFrontmost: false)
        await notifier.update(requests: [mac], windowFrontmost: false)
        await notifier.update(requests: [mac, phone], windowFrontmost: false)
        #expect(center.posted.map(\.identifier) == ["r1", "r2"])
        let first = center.posted[0]
        #expect(first.title == "Belfry Beta: pairing request")
        #expect(first.body.hasPrefix("Brennan's MacBook Air wants to pair. Code 123 456."))
        #expect(PairingNotification.request(userInfo: first.userInfo) == mac)

        // Approved, rejected or expired: its notification goes.
        await notifier.update(requests: [phone], windowFrontmost: false)
        #expect(center.removed == ["r1"])
        notifier.answered("r2")
        #expect(center.removed == ["r1", "r2"] && notifier.shown.isEmpty)
        await notifier.update(requests: [phone], windowFrontmost: false)
        #expect(center.posted.count == 2, "an answered request is never notified again")
    }

    @Test func theWindowInFrontTakesThemAwayAndIsNeverDoubledLater() async {
        let center = FakeNotificationCenter()
        let notifier = PairingNotifier(center: center, permission: MemoryPermissionStore(), variant: .prod)
        await notifier.update(requests: [mac], windowFrontmost: false)
        await notifier.update(requests: [mac, phone], windowFrontmost: true)
        #expect(center.posted.map(\.identifier) == ["r1"] && center.removed == ["r1"])
        await notifier.update(requests: [mac, phone], windowFrontmost: false)
        #expect(center.posted.count == 1, "seen in the window or notified: not again")
    }

    @Test func aPINIsNotifiedReplacedHiddenWhenLockedAndTakenAway() async {
        let center = FakeNotificationCenter()
        let notifier = PairingNotifier(center: center, permission: MemoryPermissionStore(), variant: .beta)
        var pin = LocalPINPairing(id: "p1", deviceName: "MacBook", keyHash: "ab", pin: "4821", triesLeft: 3, pinsLeft: 2)
        await notifier.updatePIN(pin, windowFrontmost: false, screenLocked: false)
        #expect(center.postedPINs.count == 1)
        let first = center.postedPINs[0].0
        #expect(first.title == "Belfry Beta: Pair a Device" && first.body == "MacBook wants to pair: 4821")
        #expect(first.identifier == "pin-p1" && first.showsPIN && !center.postedPINs[0].1)
        #expect(PairingNotification.response(action: "", userInfo: first.userInfo) == .show)

        // A failed try doesn't notify again; a new PIN replaces it in place.
        pin.triesLeft = 2
        await notifier.updatePIN(pin, windowFrontmost: false, screenLocked: false)
        #expect(center.postedPINs.count == 1)
        pin.pin = "0193"
        pin.triesLeft = 3
        await notifier.updatePIN(pin, windowFrontmost: false, screenLocked: false)
        #expect(center.postedPINs.count == 2 && center.postedPINs[1].0.body == "MacBook wants to pair: 0193")

        // The screen locks: the PIN comes off, quietly.
        await notifier.updatePIN(pin, windowFrontmost: false, screenLocked: true)
        #expect(center.postedPINs.count == 3 && center.postedPINs[2].1)
        let locked = center.postedPINs[2].0
        #expect(!locked.showsPIN && !locked.body.contains("0193") && locked.identifier == "pin-p1")
        #expect(locked.body == "MacBook wants to pair. Open Pair a Device to see the PIN.")

        // Paired or gone: the notification goes, and isn't posted again.
        await notifier.updatePIN(nil, windowFrontmost: false, screenLocked: false)
        #expect(center.removed == ["pin-p1"] && notifier.shownPIN == nil)
        await notifier.updatePIN(pin, windowFrontmost: false, screenLocked: false)
        #expect(center.postedPINs.count == 3)
    }

    @Test func aPINWhileLockedNeverCarriesItAndTheWindowInFrontTakesItAway() async {
        let center = FakeNotificationCenter()
        let notifier = PairingNotifier(center: center, permission: MemoryPermissionStore(), variant: .prod)
        let pin = LocalPINPairing(id: "p2", deviceName: "iPad", keyHash: "cd", pin: "7777", triesLeft: 3, pinsLeft: 2)
        await notifier.updatePIN(pin, windowFrontmost: false, screenLocked: true)
        #expect(center.postedPINs.map(\.0.body) == ["iPad wants to pair. Open Pair a Device to see the PIN."])
        await notifier.updatePIN(pin, windowFrontmost: true, screenLocked: false)
        #expect(center.removed == ["pin-p2"])
        let seen = LocalPINPairing(id: "p3", deviceName: "iPad", keyHash: "cd", pin: "1111", triesLeft: 3, pinsLeft: 2)
        await notifier.updatePIN(seen, windowFrontmost: true, screenLocked: false)
        await notifier.updatePIN(seen, windowFrontmost: false, screenLocked: false)
        #expect(center.postedPINs.count == 1, "seen in the window: not notified later")
    }

    @Test func plans() {
        let plan = PairingNotifier.plan(requests: [mac, phone], handled: ["r1"], shown: ["r1", "r9"], windowFrontmost: false)
        #expect(plan.post == [phone] && plan.remove == ["r9"])
        let front = PairingNotifier.plan(requests: [mac, phone], handled: [], shown: ["r1"], windowFrontmost: true)
        #expect(front.post.isEmpty && front.remove == ["r1"])
    }

    @Test func asksForPermissionOnceOnly() async {
        let center = FakeNotificationCenter(), store = MemoryPermissionStore()
        let notifier = PairingNotifier(center: center, permission: store, variant: .beta)
        await notifier.requestPermissionOnce()
        await notifier.requestPermissionOnce()
        #expect(center.authorizationRequests == 1 && store.askedForPermission)
        let later = PairingNotifier(center: center, permission: store, variant: .beta)
        await later.requestPermissionOnce()
        #expect(center.authorizationRequests == 1)
    }

    @Test func mapsResponses() {
        let info = PairingNotification(request: mac, variant: .beta).userInfo
        #expect(PairingNotification.response(action: PairingNotification.approveAction, userInfo: info) == .approve(mac))
        #expect(PairingNotification.response(action: PairingNotification.rejectAction, userInfo: info) == .reject(mac))
        #expect(PairingNotification.response(action: "com.apple.UNNotificationDefaultActionIdentifier", userInfo: info) == .show)
        #expect(PairingNotification.response(action: PairingNotification.approveAction, userInfo: [:]) == .show)
    }
}

final class MemoryLaunchStore: LaunchStateStore, @unchecked Sendable {
    let state = Mutex<(launched: Bool, relaunch: Date?)>((false, nil))
    var hasLaunched: Bool { state.withLock { $0.launched } }
    func setLaunched() { state.withLock { $0.launched = true } }
    var updateRelaunchRequestedAt: Date? { state.withLock { $0.relaunch } }
    func setUpdateRelaunchRequested(at date: Date?) { state.withLock { $0.relaunch = date } }
}

@Suite struct LaunchWindowTests {
    func context(first: Bool = false, open: Bool = false, loginItem: Bool = false, update: Bool = false,
                 action: Bool = false) -> LaunchContext {
        LaunchContext(firstLaunch: first, openApplicationEvent: open, launchedAsLoginItem: loginItem,
                      relaunchedAfterUpdate: update, launchedForAction: action)
    }

    @Test func showsStatusForTheFirstLaunchAndTheUsersOwn() {
        #expect(context(first: true).showsStatus)
        #expect(context(open: true).showsStatus)
        #expect(!context().showsStatus, "unsure: nothing shows")
        #expect(!context(first: true, open: true, loginItem: true).showsStatus)
        #expect(!context(first: true, open: true, update: true).showsStatus)
        #expect(!context(open: true, action: true).showsStatus, "a URL or notification shows its own window")
    }

    @Test func sparklesRelaunchIsToldApart() {
        let store = MemoryLaunchStore()
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(!UpdateRelaunch.consume(store: store, lastBuild: "3", currentBuild: "3", now: now))
        UpdateRelaunch.willRelaunch(store: store, now: now.addingTimeInterval(-5))
        #expect(UpdateRelaunch.consume(store: store, lastBuild: "3", currentBuild: "3", now: now))
        #expect(store.updateRelaunchRequestedAt == nil, "consumed")
        #expect(!UpdateRelaunch.consume(store: store, lastBuild: "3", currentBuild: "3", now: now))

        UpdateRelaunch.willRelaunch(store: store, now: now.addingTimeInterval(-3600))
        #expect(!UpdateRelaunch.consume(store: store, lastBuild: "3", currentBuild: "3", now: now), "a stale flag")
        #expect(UpdateRelaunch.consume(store: store, lastBuild: "3", currentBuild: "4", now: now), "a new build")
        #expect(!UpdateRelaunch.consume(store: store, lastBuild: nil, currentBuild: "4", now: now), "first launch")
    }
}

@MainActor @Suite struct RunAtLoginTests {
    /// Nothing registers the agent but an explicit install: making the manager, refreshing it and
    /// reading its plan never do.
    @Test func nothingRegistersOnItsOwn() async {
        let service = FakeAgentService()
        let manager = AgentManager(layout: BelfryAppLayout(variant: .beta, home: URL(fileURLWithPath: "/nonexistent")),
                                   service: service, legacy: nil, migration: nil)
        manager.refresh()
        _ = manager.installPlan()
        #expect(service.calls.isEmpty && !manager.isInstalled)
    }
}
