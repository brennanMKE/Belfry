// AgentManager.swift

import Foundation
import Observation
import ServiceManagement
import os

/// What `SMAppService` says about the app's agent. Registration only: whether belfry-host
/// actually answers is the status route's to say.
public enum AgentRegistration: Sendable, Equatable {
    case notRegistered
    /// Registered, but the user has to allow it in System Settings → Login Items.
    case requiresApproval
    case enabled
    /// The bundle has no such plist.
    case notFound
}

/// The agent's registration, behind a protocol so the flow is testable without launchd.
public protocol AgentService: Sendable {
    var registration: AgentRegistration { get }
    func register() throws
    func unregister() async throws
}

/// The real thing: `SMAppService.agent(plistName:)`. Call only from a user action.
public struct LaunchAgentService: AgentService {
    public let plistName: String

    public init(plistName: String) {
        self.plistName = plistName
    }

    private var service: SMAppService { SMAppService.agent(plistName: plistName) }

    public var registration: AgentRegistration {
        switch service.status {
        case .notRegistered: .notRegistered
        case .requiresApproval: .requiresApproval
        case .enabled: .enabled
        case .notFound: .notFound
        @unknown default: .notRegistered
        }
    }

    public func register() throws { try service.register() }
    public func unregister() async throws { try await service.unregister() }

    /// Opens System Settings → Login Items, where a `requiresApproval` agent is allowed.
    public static func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// install-agent.sh's `co.sstools.belfry-host`: found by its plist, removed by the app (which
/// may spawn `launchctl`; the libraries never do).
public protocol LegacyAgent: Sendable {
    var isInstalled: Bool { get }
    /// Stops it (ending every shell it serves) and deletes its plist.
    func remove() async throws
}

/// The pid of the belfry-host answering on the variant's socket, nil when nothing does.
public protocol ServerProbe: Sendable {
    func runningPID() async -> Int32?
}

/// What installing has to do first, for the UI to ask about.
public enum InstallStep: Sendable, Equatable {
    /// A belfry-host started by hand serves the variant's ports; stopping it ends its shells.
    case stopHandStartedServer(HandStartedServer)
    /// install-agent.sh's agent serves the same ports; removing it ends its shells.
    case removeLegacyAgent(label: String, runningTerminals: Int?)
    /// Data from install-agent.sh's folder moves to the app's (`movable` names).
    case migrateData([String])
    case register
}

@MainActor
@Observable
public final class AgentManager {
    public private(set) var registration: AgentRegistration
    public private(set) var lastError: String?
    public private(set) var busy = false

    public let layout: BelfryAppLayout
    private let service: any AgentService
    private let legacy: (any LegacyAgent)?
    private let migration: DataMigration?
    private let stopper: (any ServerStopper)?
    private let probe: (any ServerProbe)?
    private let pause: @Sendable (Duration) async -> Void
    private static let logger = Logger(subsystem: "co.sstools.Belfry", category: "agent")

    /// `stopper` and `probe` stop a hand-started belfry-host and see it gone; `pause` spaces the
    /// probes (tests pass one that returns at once).
    public init(layout: BelfryAppLayout, service: any AgentService, legacy: (any LegacyAgent)?, migration: DataMigration?,
                stopper: (any ServerStopper)? = nil, probe: (any ServerProbe)? = nil,
                pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.layout = layout
        self.service = service
        self.legacy = layout.variant == .prod ? legacy : nil
        self.migration = migration
        self.stopper = stopper
        self.probe = probe
        self.pause = pause
        registration = service.registration
    }

    public var isInstalled: Bool { registration == .enabled || registration == .requiresApproval }

    public func refresh() {
        registration = service.registration
    }

    /// The steps `install` would take, in order; `legacyTerminals` is how many shells the legacy
    /// agent serves, when known.
    public func installPlan(legacyTerminals: Int? = nil, handStarted: HandStartedServer? = nil) -> [InstallStep] {
        var steps: [InstallStep] = []
        if let handStarted { steps.append(.stopHandStartedServer(handStarted)) }
        if let legacy, legacy.isInstalled, let label = layout.legacyAgentLabel {
            steps.append(.removeLegacyAgent(label: label, runningTerminals: legacyTerminals))
        }
        if let migration, migration.state == .needed {
            steps.append(.migrateData(migration.movable))
        }
        steps.append(.register)
        return steps
    }

    /// How long `install` waits for a stopped hand-started server to stop answering.
    public static let stopAttempts = 50
    public static let stopInterval = Duration.milliseconds(200)

    /// Runs the plan. Removing the legacy agent or stopping `stoppingHandStarted` ends shells, so
    /// each happens only when the user confirmed it; without it, install stops before touching
    /// anything. A hand-started server is stopped only if it is still the one answering, and
    /// nothing is registered until it stops answering.
    public func install(removingLegacyAgent: Bool, stoppingHandStarted handStarted: HandStartedServer? = nil) async {
        busy = true
        defer { busy = false; refresh() }
        lastError = nil
        do {
            if let handStarted {
                guard try await stop(handStarted) else { return }
            }
            if let legacy, legacy.isInstalled {
                guard removingLegacyAgent else {
                    lastError = "install-agent.sh's belfry-host is still installed; remove it first"
                    return
                }
                try await legacy.remove()
                Self.logger.info("removed the legacy agent")
            }
            if let migration {
                if case .conflict(let names) = migration.state {
                    // The app's folder already has data; keep it and leave the legacy folder alone.
                    Self.logger.notice("not migrating: \(names.count) items already in the app's data folder")
                } else {
                    try migration.run()
                }
            }
            try service.register()
            Self.logger.info("registered the agent")
        } catch {
            lastError = "\(error)"
            Self.logger.error("install failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// False (with `lastError` set) when the server changed or didn't stop in time.
    private func stop(_ server: HandStartedServer) async throws -> Bool {
        guard let stopper, let probe else {
            lastError = "can't stop belfry-host from this build"
            return false
        }
        guard await probe.runningPID() == server.pid else {
            lastError = "the running belfry-host changed; check its status and try again"
            return false
        }
        try stopper.stop(pid: server.pid)
        Self.logger.notice("asked the hand-started belfry-host (pid \(server.pid)) to stop")
        for _ in 0..<Self.stopAttempts {
            if await probe.runningPID() == nil { return true }
            await pause(Self.stopInterval)
        }
        if await probe.runningPID() == nil { return true }
        lastError = "belfry-host (pid \(server.pid)) is still answering; not starting it at login"
        Self.logger.error("the hand-started belfry-host didn't stop in time")
        return false
    }

    public func uninstall() async {
        busy = true
        defer { busy = false; refresh() }
        lastError = nil
        do {
            try await service.unregister()
            Self.logger.info("unregistered the agent")
        } catch {
            lastError = "\(error)"
            Self.logger.error("uninstall failed: \(String(describing: error), privacy: .public)")
        }
    }
}
