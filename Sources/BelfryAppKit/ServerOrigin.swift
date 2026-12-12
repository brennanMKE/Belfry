// ServerOrigin.swift

#if os(macOS)
import BelfryProtocol
import Foundation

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
#endif
