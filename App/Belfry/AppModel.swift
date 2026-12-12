// AppModel.swift

import AppKit
import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import BelfryShell
import Foundation
import Observation
import os

/// The app's state: the host's status over the variant's socket, who started it, the agent's
/// registration, the pairing window and the paired devices. Nothing registers, removes, starts,
/// stops or migrates except from a user action. `readOnly` (the debug `--ui-check` and
/// `--read-only`) also keeps it from opening or closing the server's pairing window, handing
/// off, and asking for or posting notifications.
@MainActor
@Observable
final class AppModel {
    let variant = AppVariant.current
    let layout: BelfryAppLayout
    let agent: AgentManager
    let updater: Updater
    let readOnly: Bool
    private(set) var status: HostStatus = .unknown
    /// Who started the running host; nil until launchd has been asked (or nothing runs).
    private(set) var origin: ServerOrigin?
    private(set) var pairing: LocalPairingState?
    /// The last approval's outcome, shown under the requests.
    private(set) var pairingNotice: String?
    private(set) var devices: [LocalDevice] = []
    private(set) var legacyTerminals: Int?
    /// The web UI's setup code, read live from the host while the Status window shows (issue 0035).
    private(set) var webSetup: LocalWebSetupCode?
    var lastError: String?
    /// The last Start, Stop or Restart Server's outcome, for the Status window.
    var serverMessage: String?
    private(set) var serverBusy = false
    /// Windows on screen; status is polled faster while any is.
    var visibleWindows: Set<AppWindowKind> = []

    private let client: UnixSocketLocalTierClient
    private let launchd: any LaunchdControl = Launchctl()
    let notifier: PairingNotifier
    /// Whether the Pairing window is key in the active app (set by `AppWindows`).
    @ObservationIgnored var pairingWindowFrontmost: () -> Bool = { false }
    /// Whether the screen is locked, so a PIN notification leaves the PIN out.
    @ObservationIgnored var screenLocked: () -> Bool = { ScreenLock.isLocked }
    @ObservationIgnored private var screenLockObservers: [NSObjectProtocol] = []
    /// Opens a window the way the menu does (set by `AppWindows`).
    @ObservationIgnored var showWindow: (AppWindowKind) -> Void = { _ in }
    @ObservationIgnored private var notificationWatch: Task<Void, Never>?
    @ObservationIgnored private var originPID: Int32?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var pairingWatch: Task<Void, Never>?
    @ObservationIgnored private var openedPairing = false
    /// Approved on this Mac, still confirming on the device: key hash → name.
    @ObservationIgnored private var awaiting: [String: String] = [:]
    /// Devices seen pairing by PIN while the window shows: key hash → name.
    @ObservationIgnored private var pinDevices: [String: String] = [:]
    private static let logger = Logger(subsystem: AppVariant.current.bundleIdentifier, category: "app")

    init(readOnly: Bool = false) {
        self.readOnly = readOnly
        let layout = BelfryAppLayout(variant: variant)
        self.layout = layout
        client = layout.adminClient()
        agent = AgentManager(layout: layout, service: LaunchAgentService(plistName: layout.agentPlistName),
                             legacy: LaunchctlLegacyAgent(layout: layout), migration: DataMigration(layout: layout),
                             stopper: readOnly ? nil : SignalStopper(), probe: SocketProbe(client: client))
        updater = Updater()
        let center: any PairingNotificationCenter = readOnly ? NoNotifications() : UserNotificationCenter()
        notifier = PairingNotifier(center: center, permission: DefaultsNotificationPermissionStore(), variant: variant)
        (center as? UserNotificationCenter)?.onResponse = { [weak self] response in
            guard let self else { return }
            if response == .show { showWindow(.pairing) } else { Task { await self.handle(response) } }
        }
        if !readOnly { observeScreenLock() }
        if BelfryVariant(bundleIdentifier: Bundle.main.bundleIdentifier) != variant {
            Self.logger.fault("bundle id \(Bundle.main.bundleIdentifier ?? "-", privacy: .public) doesn't match the \(self.variant.rawValue, privacy: .public) build")
        }
        polling = Task { [weak self] in
            var first = true
            while !Task.isCancelled {
                await self?.refreshStatus()
                if first, self?.readOnly == false {
                    first = false
                    await self?.handOffAfterUpdate()
                }
                let fast = self?.visibleWindows.isEmpty == false
                try? await Task.sleep(for: .seconds(fast ? 3 : 10))
            }
        }
    }

    var menuBarIcon: MenuBarIcon { MenuBarIcon(status: status, variant: variant) }
    var statusRows: StatusRows { StatusRows(status: status, origin: origin, variant: variant) }

    /// The running host when it was started by hand, for the install confirmation.
    var handStartedServer: HandStartedServer? {
        guard origin == .byHand, let report = status.report else { return nil }
        return HandStartedServer(pid: report.pid, runningTerminals: report.terminals.running)
    }

    func refreshStatus() async {
        agent.refresh()
        let result: Result<BelfryStatusReport, any Error>
        do { result = .success(try await client.serverStatus()) } catch { result = .failure(error) }
        status = HostStatus(result, variant: variant)
        await refreshWebSetup()
        await refreshOrigin()
        watchForNotifications()
    }

    /// Asks launchd again only when the pid changes (a hand-off keeps it, and its origin).
    private func refreshOrigin() async {
        guard let pid = status.report?.pid else {
            origin = nil
            originPID = nil
            return
        }
        guard pid != originPID || origin == .unknown else { return }
        let agentJob = await launchd.job(label: layout.agentLabel)
        let legacyJob: LaunchdJob? = if let label = layout.legacyAgentLabel { await launchd.job(label: label) } else { nil }
        origin = ServerOrigin.decide(serverPID: pid, agent: agentJob, legacy: legacyJob)
        originPID = pid
    }

    /// Issue 0025's hand-off after a Sparkle update (see `UpdateHandoff`).
    private func handOffAfterUpdate() async {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let handoff = UpdateHandoff(currentBuild: build, store: DefaultsHandoffStore())
        _ = await handoff.run(client: client, agentEnabled: agent.registration == .enabled, hostRunning: status.report != nil)
    }

    func openWebUI() {
        guard let url = status.webURL else { return }
        NSWorkspace.shared.open(url)
    }

    var webSetupRow: String? { WebSetupText.statusRow(webSetup) }
    var offersNewSetupCode: Bool { !readOnly && WebSetupText.offersNewCode(webSetup) }
    var localOnlyWebNote: String? { WebSetupText.localOnlyNote(origin: status.report?.origin) }

    /// Always the live code: a new host process (not a hand-off) makes a new one.
    private func refreshWebSetup() async {
        guard status.report != nil, visibleWindows.contains(.status) else {
            if status.report == nil { webSetup = nil }
            return
        }
        webSetup = try? await client.webSetupCode(renew: false)
    }

    func copySetupCode() {
        guard let code = webSetup?.code else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    func newSetupCode() async {
        guard !readOnly else { return }
        do {
            webSetup = try await client.webSetupCode(renew: true)
        } catch {
            lastError = "Couldn't make a new setup code: \(error)"
        }
    }

    // MARK: - Windows

    func windowAppeared(_ kind: AppWindowKind) {
        visibleWindows.insert(kind)
        switch kind {
        case .status, .settings: Task { await refreshStatus() }
        case .devices: Task { await loadDevices() }
        case .pairing:
            startPairing()
            // The first time pairing is opened from the app, never at launch.
            if !readOnly { Task { await notifier.requestPermissionOnce() } }
        }
    }

    func windowClosed(_ kind: AppWindowKind) {
        visibleWindows.remove(kind)
        if kind == .pairing { stopPairing() }
    }

    // MARK: - Agent

    func refreshLegacyTerminals() async {
        guard let path = layout.legacySocketPath, agent.installPlan().contains(where: {
            if case .removeLegacyAgent = $0 { true } else { false }
        }) else {
            legacyTerminals = nil
            return
        }
        let legacyClient = UnixSocketLocalTierClient(socketPath: path, client: BelfryLocalAdmin.client)
        legacyTerminals = (try? await legacyClient.serverStatus())?.terminals.running
    }

    func install(removingLegacyAgent: Bool, stoppingHandStarted handStarted: HandStartedServer? = nil) async {
        guard !readOnly else { return }
        await agent.install(removingLegacyAgent: removingLegacyAgent, stoppingHandStarted: handStarted)
        await refreshStatus()
    }

    func uninstall() async {
        guard !readOnly else { return }
        await agent.uninstall()
        await refreshStatus()
    }

    // MARK: - Pairing

    /// Watches the server's pairing state while the window shows, opening the server's window
    /// first when it's closed and `mayOpen` (never when it's already open: that would cancel its
    /// requests).
    func startPairing(mayOpen: Bool = true) {
        pairingWatch?.cancel()
        pairingWatch = Task { [weak self] in await self?.watchPairing(mayOpen: mayOpen) }
    }

    private func watchPairing(mayOpen: Bool) async {
        var mayOpen = mayOpen && !readOnly
        var step: PairingDisplay.Step?
        while !Task.isCancelled {
            do {
                let state: LocalPairingState
                switch step {
                case .open:
                    state = try await client.openPairing(seconds: nil)
                    openedPairing = true
                case .waitForChange(let known):
                    state = try await client.pairingState(waitingUnlessChangedFrom: known)
                case .pause, nil:
                    state = try await client.pairingState(waitingUnlessChangedFrom: nil)
                }
                guard !Task.isCancelled else { return }
                pairing = state
                lastError = nil
                await notifier.update(requests: state.open ? state.requests : [], windowFrontmost: pairingWindowFrontmost())
                await notifier.updatePIN(state.open ? state.pin : nil, windowFrontmost: pairingWindowFrontmost(),
                                         screenLocked: screenLocked())
                if let pin = state.pin { pinDevices[pin.keyHash] = pin.deviceName }
                if !pinDevices.isEmpty { await checkPINPaired(windowOpen: state.open) }
                if !awaiting.isEmpty { await checkAwaited(windowOpen: state.open) }
                let next = PairingDisplay.next(after: state, mayOpen: mayOpen, awaitingApproval: !awaiting.isEmpty)
                mayOpen = false
                step = next
                if case .pause(let pause) = next { try await Task.sleep(for: pause) }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                lastError = Self.describe(error)
                step = nil
                try? await Task.sleep(for: PairingDisplay.closedPause)
            }
        }
    }

    /// Reports a device that paired by PIN once the window closes with it in the store.
    private func checkPINPaired(windowOpen: Bool) async {
        guard !windowOpen, let paired = try? await client.devices() else { return }
        devices = paired
        if let name = pinDevices.first(where: { entry in paired.contains { $0.keyHash == entry.key } })?.value {
            pairingNotice = PairingDisplay.approvedNotice(name, paired: true)
        }
        pinDevices.removeAll()
    }

    /// Reports approved devices that finished pairing, and those the window closed on.
    private func checkAwaited(windowOpen: Bool) async {
        guard let paired = try? await client.devices() else { return }
        devices = paired
        for (hash, name) in awaiting where paired.contains(where: { $0.keyHash == hash }) {
            awaiting[hash] = nil
            pairingNotice = PairingDisplay.approvedNotice(name, paired: true)
        }
        if !windowOpen, let name = awaiting.values.first {
            awaiting.removeAll()
            pairingNotice = "\(name) didn't finish pairing before the window closed."
        }
    }

    func stopPairing() {
        pairingWatch?.cancel()
        pairingWatch = nil
        let close = !readOnly && PairingDisplay.closesServerWindow(openedByApp: openedPairing, awaitingApproval: !awaiting.isEmpty)
        openedPairing = false
        awaiting.removeAll()
        pinDevices.removeAll()
        pairing = nil
        pairingNotice = nil
        Task {
            if close { try? await client.closePairing() }
            await refreshStatus()
        }
    }

    func confirm(_ request: LocalPairingRequest) async {
        guard !readOnly else { return }
        do {
            let response = try await client.confirmPairing(request.id)
            notifier.answered(request.id)
            pairing?.requests.removeAll { $0.id == request.id }
            if let device = response.paired {
                pairingNotice = PairingDisplay.approvedNotice(device.name, paired: true)
                await loadDevices()
            } else {
                awaiting[request.keyHash] = request.deviceName
                pairingNotice = PairingDisplay.approvedNotice(request.deviceName, paired: false)
            }
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    func reject(_ request: LocalPairingRequest) async {
        guard !readOnly else { return }
        do {
            try await client.rejectPairing(request.id)
            notifier.answered(request.id)
            pairing?.requests.removeAll { $0.id == request.id }
            pairingNotice = "Rejected \(request.deviceName)."
        } catch {
            lastError = Self.describe(error)
        }
    }

    // MARK: - Pairing notifications

    /// While the server's pairing window is open, follows its requests so each one that arrives
    /// while the Pairing window isn't in front gets a notification; clears them once it closes.
    private func watchForNotifications() {
        guard !readOnly else { return }
        let open = status.report?.pairing?.open == true
        if open, notificationWatch == nil {
            notificationWatch = Task { [weak self] in
                await self?.followPairingForNotifications()
                self?.notificationWatch = nil
            }
        } else if !open, notificationWatch == nil, !notifier.shown.isEmpty || notifier.shownPIN != nil {
            Task {
                await notifier.update(requests: [], windowFrontmost: pairingWindowFrontmost())
                await notifier.updatePIN(nil, windowFrontmost: pairingWindowFrontmost(), screenLocked: screenLocked())
            }
        }
    }

    /// When the screen locks, a PIN notification on screen is replaced by one without the PIN.
    private func observeScreenLock() {
        let center = DistributedNotificationCenter.default()
        screenLockObservers.append(center.addObserver(forName: ScreenLock.lockedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pin = self.notifier.shownPIN?.pairing else { return }
                Task { await self.notifier.updatePIN(pin, windowFrontmost: self.pairingWindowFrontmost(), screenLocked: true) }
            }
        })
    }

    private func followPairingForNotifications() async {
        var known: [String]?
        while !Task.isCancelled {
            guard let state = try? await client.pairingState(waitingUnlessChangedFrom: known) else { return }
            await notifier.update(requests: state.open ? state.requests : [], windowFrontmost: pairingWindowFrontmost())
            await notifier.updatePIN(state.open ? state.pin : nil, windowFrontmost: pairingWindowFrontmost(),
                                     screenLocked: screenLocked())
            guard state.open else { return }
            known = state.waitKnown
        }
    }

    /// Approve or Reject from a notification: the same routes as the Pairing window.
    func handle(_ response: PairingNotification.Response) async {
        switch response {
        case .approve(let request): await confirm(request)
        case .reject(let request): await reject(request)
        case .show: break
        }
    }

    // MARK: - Server

    /// Start Server: kickstarts the login item's job; it never registers it.
    func startServer() async {
        guard !readOnly else { return }
        serverBusy = true
        defer { serverBusy = false }
        await refreshStatus()
        agent.refresh()
        let plan = ServerControl.startPlan(answeringPID: status.report?.pid, job: await launchd.job(label: layout.agentLabel))
        if let message = StartServerMessage.text(for: plan, registration: agent.registration) {
            serverMessage = message
            return
        }
        guard plan == .kickstart else { return }
        do {
            try await launchd.kickstart(label: layout.agentLabel)
            for _ in 0..<ServerControl.attempts {
                if await ServerControl.answeringPID(client) != nil { break }
                try await Task.sleep(for: ServerControl.interval)
            }
            await refreshStatus()
            serverMessage = status.report.map { "Started (pid \($0.pid))." } ?? "launchd started belfry-host, but it doesn't answer yet."
        } catch {
            serverMessage = "\(error)"
        }
    }

    /// What Stop Server would do now, after reading the status again; nil when nothing runs.
    func stopPlan() async -> StopServerPlan? {
        await refreshStatus()
        guard let report = status.report else { return nil }
        return StopServerPlan.decide(pid: report.pid, runningShells: report.terminals.running, origin: origin,
                                     loginItemRegistered: agent.registration == .enabled, variant: variant)
    }

    /// SIGTERM to the server the user confirmed stopping, if it still answers as `pid`.
    func stopServer(pid: Int32) async {
        guard !readOnly else { return }
        serverBusy = true
        defer { serverBusy = false }
        let client = self.client
        do {
            switch try await ServerControl.stop(pid: pid, stopper: SignalStopper(),
                                                answering: { await ServerControl.answeringPID(client) },
                                                pause: { try await Task.sleep(for: $0) }) {
            case .stopped: serverMessage = "Stopped (pid \(pid))."
            case .changed: serverMessage = "The running server changed; check its status and try again."
            case .stillAnswering: serverMessage = "pid \(pid) is still answering."
            }
        } catch {
            serverMessage = "Couldn't stop pid \(pid): \(error.localizedDescription)"
        }
        await refreshStatus()
    }

    /// Restart Server: the hand-off, which keeps the pid and every shell.
    func restartServer() async {
        guard !readOnly, let before = status.report else { return }
        serverBusy = true
        defer { serverBusy = false }
        do {
            let accepted = try await client.handoff(LocalHandoffRequest())
            for _ in 0..<ServerControl.attempts {
                if let report = try? await client.serverStatus(), (report.handoffs ?? 0) > accepted.handoffs { break }
                try await Task.sleep(for: ServerControl.interval)
            }
            await refreshStatus()
            serverMessage = status.report?.pid == before.pid ? "Restarted in place (pid \(before.pid)), shells kept." : "Restarted."
        } catch {
            serverMessage = Self.describe(error)
        }
    }

    // MARK: - Devices

    func loadDevices() async {
        do {
            devices = try await client.devices()
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    func setPermission(_ name: String, on: Bool, for device: LocalDevice) async {
        guard !readOnly else { return }
        do {
            let updated = try await client.setDevicePermissions(
                device.keyHash, DevicePermissionOption.toggled(device.permissions, name, on: on))
            if let index = devices.firstIndex(where: { $0.keyHash == updated.keyHash }) { devices[index] = updated }
        } catch {
            lastError = Self.describe(error)
        }
    }

    func unpair(_ device: LocalDevice) async {
        guard !readOnly else { return }
        do {
            try await client.unpairDevice(device.keyHash)
            devices.removeAll { $0.keyHash == device.keyHash }
        } catch {
            lastError = Self.describe(error)
        }
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalTierError)?.message ?? error.localizedDescription
    }
}
