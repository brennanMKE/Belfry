// UpdateHandoff.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
import Foundation
import os

/// After a Sparkle update replaces the app, the agent's belfry-host still runs the old binary
/// from the same path. On the new build's first launch the app asks it to exec the new one in
/// place (issue 0025's hand-off), which keeps every shell. The host checks the binary first and
/// refuses (409) when it can't adopt its state; then it keeps running the old build until its
/// next restart.
public struct UpdateHandoff: Sendable {
    /// Where the last build that handed off (or first saw the host) is remembered.
    public protocol Store: Sendable {
        var lastBuild: String? { get }
        func setLastBuild(_ build: String)
    }

    public enum Decision: Sendable, Equatable {
        /// First launch of any build: remember it, nothing to hand off.
        case record
        case handOff
        case nothing
    }

    public static func decide(currentBuild: String, lastBuild: String?, agentEnabled: Bool, hostRunning: Bool) -> Decision {
        guard let lastBuild else { return .record }
        guard lastBuild != currentBuild else { return .nothing }
        return agentEnabled && hostRunning ? .handOff : .nothing
    }

    public let currentBuild: String
    public let store: any Store
    private static let logger = Logger(subsystem: "co.sstools.Belfry", category: "update")

    public init(currentBuild: String, store: any Store) {
        self.currentBuild = currentBuild
        self.store = store
    }

    /// Hands off when `decide` says so and records the build once the host has taken it (or
    /// when there was nothing to do). A refusal leaves the build unrecorded, to try again at the
    /// next launch.
    public func run(client: any LocalTierClient, agentEnabled: Bool, hostRunning: Bool) async -> Decision {
        let decision = Self.decide(currentBuild: currentBuild, lastBuild: store.lastBuild, agentEnabled: agentEnabled,
                                   hostRunning: hostRunning)
        switch decision {
        case .record:
            store.setLastBuild(currentBuild)
        case .nothing:
            if hostRunning || !agentEnabled { store.setLastBuild(currentBuild) }
        case .handOff:
            do {
                let response = try await client.handoff(LocalHandoffRequest())
                Self.logger.info("handed off to the updated belfry-host (pid \(response.pid), \(response.running) terminals)")
                store.setLastBuild(currentBuild)
            } catch {
                Self.logger.error("hand-off after the update failed: \(String(describing: error), privacy: .public)")
            }
        }
        return decision
    }
}

/// The store in the app's defaults.
public struct DefaultsHandoffStore: UpdateHandoff.Store, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "lastHandedOffBuild"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var lastBuild: String? { defaults.string(forKey: key) }
    public func setLastBuild(_ build: String) { defaults.set(build, forKey: key) }
}

/// Whether a build's Info.plist names a Sparkle feed and key; without both the updater stays off.
public enum SparkleSettings {
    public static func isConfigured(info: [String: Any]) -> Bool {
        guard let feed = info["SUFeedURL"] as? String, let key = info["SUPublicEDKey"] as? String else { return false }
        return URL(string: feed)?.scheme == "https" && !key.isEmpty
    }
}
#endif
