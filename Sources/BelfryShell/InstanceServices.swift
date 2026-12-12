// InstanceServices.swift

import BelfryProtocol
import Foundation

/// Runs one command to the end: its exit status and stdout plus stderr. Tests pass a recorder.
public typealias ServiceCommandRunner = @Sendable (_ executable: String, _ arguments: [String]) async throws -> (Int32, String)

public enum ServiceCommands {
    public static let live: ServiceCommandRunner = { executable, arguments in
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
    }

    static func check(_ result: (Int32, String), _ what: String) throws {
        guard result.0 == 0 else {
            let reason = result.1.split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit \(result.0)"
            throw LaunchdError("\(what) failed: \(reason)")
        }
    }
}

/// An instance as a LaunchAgent in `~/Library/LaunchAgents` (`co.sstools.Belfry.host.<tag>`),
/// bootstrapped into and booted out of the user's gui domain.
public struct LaunchAgentServiceManager: InstanceServiceManager {
    public let launchAgents: URL
    public let registry: BelfryInstanceRegistry
    public let uid: UInt32
    let run: ServiceCommandRunner

    public init(registry: BelfryInstanceRegistry = .current(),
                launchAgents: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents"),
                uid: UInt32 = getuid(), run: @escaping ServiceCommandRunner = ServiceCommands.live) {
        self.registry = registry
        self.launchAgents = launchAgents
        self.uid = uid
        self.run = run
    }

    static let launchctl = "/bin/launchctl"

    func plistURL(_ label: String) -> URL { launchAgents.appendingPathComponent(label + ".plist") }
    var domain: String { "gui/\(uid)" }

    public func plan(for instance: BelfryInstance, hostExecutable: String) -> InstanceServicePlan {
        let label = instance.launchAgentLabel
        let data = (try? BelfryServiceDefinition.launchAgentData(instance, hostExecutable: hostExecutable,
                                                                 log: registry.logURL(instance.tag))) ?? Data()
        return InstanceServicePlan(kind: "launchd", label: label, file: plistURL(label).path,
                                   contents: String(decoding: data, as: UTF8.self),
                                   commands: ["launchctl bootstrap \(domain) \(plistURL(label).path)"])
    }

    public func isInstalled(_ instance: BelfryInstance) async -> Bool? {
        guard let result = try? await run(Self.launchctl, ["print", "\(domain)/\(instance.launchAgentLabel)"]) else { return nil }
        switch LaunchdJob(launchctlStatus: result.0, output: result.1) {
        case .loaded: return true
        case .notLoaded: return FileManager.default.fileExists(atPath: plistURL(instance.launchAgentLabel).path)
        case .unknown: return nil
        }
    }

    public func install(_ plan: InstanceServicePlan) async throws {
        guard plan.label != BelfryVariant.prod.launchAgentLabel, plan.label != BelfryVariant.beta.launchAgentLabel else {
            throw LaunchdError("Belfry.app registers prod's and beta's agents")
        }
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: plan.file)
        try Data(plan.contents.utf8).write(to: url, options: .atomic)
        try ServiceCommands.check(try await run(Self.launchctl, ["bootstrap", domain, url.path]), "launchctl bootstrap \(plan.label)")
    }

    public func uninstall(_ instance: BelfryInstance) async throws -> Bool {
        let label = instance.launchAgentLabel
        let url = plistURL(label)
        let job = try await run(Self.launchctl, ["print", "\(domain)/\(label)"])
        let loaded: Bool
        switch LaunchdJob(launchctlStatus: job.0, output: job.1) {
        case .loaded: loaded = true
        case .notLoaded: loaded = false
        case .unknown: throw LaunchdError("can't ask launchd about \(label)")
        }
        if loaded {
            try ServiceCommands.check(try await run(Self.launchctl, ["bootout", "\(domain)/\(label)"]), "launchctl bootout \(label)")
        }
        let hadFile = FileManager.default.fileExists(atPath: url.path)
        if hadFile { try FileManager.default.removeItem(at: url) }
        return loaded || hadFile
    }
}

/// An instance as `belfry-host@<tag>.service`, from the `belfry-host@.service` template in the
/// user's systemd folder (`~/.config/systemd/user`).
public struct SystemdServiceManager: InstanceServiceManager {
    public let unitFolder: URL
    let systemctl: String
    let run: ServiceCommandRunner

    public init(unitFolder: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/systemd/user"),
                systemctl: String = "/usr/bin/systemctl", run: @escaping ServiceCommandRunner = ServiceCommands.live) {
        self.unitFolder = unitFolder
        self.systemctl = systemctl
        self.run = run
    }

    var templateURL: URL { unitFolder.appendingPathComponent(BelfryServiceDefinition.systemdTemplateName) }

    public func plan(for instance: BelfryInstance, hostExecutable: String) -> InstanceServicePlan {
        InstanceServicePlan(kind: "systemd", label: instance.systemdUnit, file: templateURL.path,
                            contents: BelfryServiceDefinition.systemdTemplate(hostExecutable: hostExecutable),
                            commands: ["systemctl --user daemon-reload", "systemctl --user enable --now \(instance.systemdUnit)"])
    }

    public func isInstalled(_ instance: BelfryInstance) async -> Bool? {
        guard let result = try? await run(systemctl, ["--user", "is-enabled", instance.systemdUnit]) else { return nil }
        return result.0 == 0
    }

    public func install(_ plan: InstanceServicePlan) async throws {
        try FileManager.default.createDirectory(at: unitFolder, withIntermediateDirectories: true)
        try Data(plan.contents.utf8).write(to: URL(fileURLWithPath: plan.file), options: .atomic)
        try ServiceCommands.check(try await run(systemctl, ["--user", "daemon-reload"]), "systemctl daemon-reload")
        try ServiceCommands.check(try await run(systemctl, ["--user", "enable", "--now", plan.label]), "systemctl enable \(plan.label)")
    }

    /// The template stays: other instances may run from it.
    public func uninstall(_ instance: BelfryInstance) async throws -> Bool {
        guard await isInstalled(instance) == true else { return false }
        try ServiceCommands.check(try await run(systemctl, ["--user", "disable", "--now", instance.systemdUnit]),
                                  "systemctl disable \(instance.systemdUnit)")
        return true
    }
}

/// `belfry server start` on Linux: the instance's `belfry-host@<tag>.service` user unit seen
/// through `LaunchdControl`. A unit that is neither enabled nor running reads as not registered
/// (install it with `belfry instance create <tag> --install`); `kickstart` is `systemctl --user
/// start`, which leaves a running unit alone. Labels that aren't units (launchd labels) read as
/// not loaded.
public struct SystemctlControl: LaunchdControl {
    let systemctl: String
    let run: ServiceCommandRunner

    public init(systemctl: String = "/usr/bin/systemctl", run: @escaping ServiceCommandRunner = ServiceCommands.live) {
        self.systemctl = systemctl
        self.run = run
    }

    public func job(label: String) async -> LaunchdJob {
        guard label.hasSuffix(".service") else { return .notLoaded }
        guard let (status, output) = try? await run(systemctl, ["--user", "show", "--property=LoadState,ActiveState,UnitFileState,MainPID", label]),
              status == 0 else { return .unknown }
        return Self.job(showOutput: output)
    }

    /// `systemctl show`'s `Key=Value` lines.
    static func job(showOutput output: String) -> LaunchdJob {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        guard let load = values["LoadState"] else { return .unknown }
        guard load == "loaded" else { return .notLoaded }
        let pid = values["MainPID"].flatMap { Int32($0) }.flatMap { $0 > 0 ? $0 : nil }
        if values["ActiveState"] == "active" || values["ActiveState"] == "activating" || values["ActiveState"] == "reloading" {
            return .loaded(pid: pid)
        }
        return ["enabled", "enabled-runtime", "linked", "linked-runtime"].contains(values["UnitFileState"] ?? "")
            ? .loaded(pid: nil) : .notLoaded
    }

    public func kickstart(label: String) async throws {
        try ServiceCommands.check(try await run(systemctl, ["--user", "start", label]), "systemctl --user start \(label)")
    }
}
