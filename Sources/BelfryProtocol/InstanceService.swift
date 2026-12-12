// InstanceService.swift

import Foundation

/// What installing an instance as a service writes and runs, shown before (and instead of)
/// installing it.
public struct InstanceServicePlan: Sendable, Equatable, Encodable {
    /// `launchd` or `systemd`.
    public var kind: String
    /// The LaunchAgent label, or the systemd unit.
    public var label: String
    /// The plist or unit file.
    public var file: String
    public var contents: String
    /// The commands `install` runs after writing `file`, as text.
    public var commands: [String]

    public init(kind: String, label: String, file: String, contents: String, commands: [String]) {
        self.kind = kind
        self.label = label
        self.file = file
        self.contents = contents
        self.commands = commands
    }
}

/// Registers and unregisters instances other than prod and beta as login services (issue 0096):
/// BelfryShell's `LaunchAgentServiceManager` (macOS) and `SystemdServiceManager` (Linux) write the
/// file and run launchctl or systemctl. Only `belfry instance create --install` and `belfry
/// instance remove` call it, from a person or with the user's go-ahead.
public protocol InstanceServiceManager: Sendable {
    func plan(for instance: BelfryInstance, hostExecutable: String) -> InstanceServicePlan
    /// Nil when it can't be told.
    func isInstalled(_ instance: BelfryInstance) async -> Bool?
    func install(_ plan: InstanceServicePlan) async throws
    /// Stops and unregisters it; false when it wasn't installed.
    func uninstall(_ instance: BelfryInstance) async throws -> Bool
}

/// For builds and tests that can't install services: plans name a LaunchAgent, nothing installs.
public struct UnavailableServiceManager: InstanceServiceManager {
    public init() {}

    public func plan(for instance: BelfryInstance, hostExecutable: String) -> InstanceServicePlan {
        InstanceServicePlan(kind: "none", label: instance.launchAgentLabel, file: "", contents: "", commands: [])
    }

    public func isInstalled(_ instance: BelfryInstance) async -> Bool? { nil }

    public func install(_ plan: InstanceServicePlan) async throws {
        throw LaunchdError("this build can't install services")
    }

    public func uninstall(_ instance: BelfryInstance) async throws -> Bool {
        throw LaunchdError("this build can't remove services")
    }
}
