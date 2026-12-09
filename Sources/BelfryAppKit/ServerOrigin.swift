// ServerOrigin.swift

import Foundation

/// What launchd says about one job label.
public enum LaunchdJob: Sendable, Equatable {
    case notLoaded
    /// Loaded; `pid` is nil while it isn't running.
    case loaded(pid: Int32?)
    /// launchctl couldn't be asked or its answer couldn't be read.
    case unknown

    /// `launchctl print gui/<uid>/<label>`'s answer: its exit status and output. Exit 113 is
    /// "Could not find service"; the job's own `pid = N` is the one indented by a single tab.
    public init(launchctlStatus status: Int32, output: String) {
        if status == 113 {
            self = .notLoaded
            return
        }
        guard status == 0 else {
            self = .unknown
            return
        }
        let pid = output.split(separator: "\n", omittingEmptySubsequences: true).lazy.compactMap { line -> Int32? in
            guard line.hasPrefix("\tpid = ") else { return nil }
            return Int32(line.dropFirst("\tpid = ".count).trimmingCharacters(in: .whitespaces))
        }.first
        self = .loaded(pid: pid)
    }

    public var pid: Int32? {
        if case .loaded(let pid) = self { pid } else { nil }
    }
}

/// Who started the belfry-host that answers on the variant's socket (roles doc, Decision 4).
public enum ServerOrigin: Sendable, Equatable {
    /// The app's LaunchAgent ("Run belfry-host at login").
    case loginItem
    /// install-agent.sh's `co.sstools.belfry-host` (prod only).
    case legacyAgent
    /// Neither agent owns its pid: someone ran it from a shell.
    case byHand
    /// launchd couldn't be asked; nothing is offered on a guess.
    case unknown

    /// `serverPID` is the status report's pid; `agent` and `legacy` are launchd's jobs for the
    /// app's label and install-agent.sh's (nil when the variant has none).
    public static func decide(serverPID: Int32, agent: LaunchdJob, legacy: LaunchdJob?) -> ServerOrigin {
        if agent.pid == serverPID { return .loginItem }
        if let legacy, legacy.pid == serverPID { return .legacyAgent }
        if agent == .unknown || legacy == .unknown { return .unknown }
        return .byHand
    }

    public var description: String {
        switch self {
        case .loginItem: "by the login item"
        case .legacyAgent: "by install-agent.sh's agent"
        case .byHand: "by hand"
        case .unknown: "unknown"
        }
    }
}

/// Asks launchd about a label; the app's implementation runs `launchctl print`.
public protocol LaunchdQuery: Sendable {
    func job(label: String) async -> LaunchdJob
}

/// A hand-started belfry-host found running, for the install confirmation.
public struct HandStartedServer: Sendable, Equatable {
    public let pid: Int32
    public let runningTerminals: Int

    public init(pid: Int32, runningTerminals: Int) {
        self.pid = pid
        self.runningTerminals = runningTerminals
    }

    /// Asked before "Run belfry-host at login" stops it.
    public var confirmationTitle: String {
        let shells = runningTerminals == 1 ? "1 running shell" : "\(runningTerminals) running shells"
        return "Stop the running server (ends \(shells)) and start it at login?"
    }

    public var confirmationMessage: String {
        "belfry-host (pid \(pid)) was started by hand. The login item can't serve the same ports while it runs."
    }
}

/// Stops a hand-started belfry-host; the app's implementation sends SIGTERM. Called only from
/// the user's confirmation.
public protocol ServerStopper: Sendable {
    func stop(pid: Int32) throws
}
