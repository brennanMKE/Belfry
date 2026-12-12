// ServerActions.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
import Foundation

/// What Stop Server does in the app, before anything is signalled.
public enum StopServerPlan: Sendable, Equatable {
    /// Nothing ends: stop at once.
    case stopNow
    /// Shells end, or a hand-started server makes way for the login item: ask first.
    case confirm(title: String, message: String, button: String)
    /// Stopping wouldn't hold; say why instead.
    case refuse(String)

    /// `origin` is who started the running server; `loginItemRegistered` is the app's agent.
    public static func decide(pid: Int32, runningShells: Int, origin: ServerOrigin?, loginItemRegistered: Bool,
                              variant: BelfryVariant) -> StopServerPlan {
        let shells = runningShells == 1 ? "1 running shell" : "\(runningShells) running shells"
        switch origin {
        case .legacyAgent:
            return .refuse("install-agent.sh's agent runs this server and launchd would start it again. Turn on Run belfry-host at login in Settings, which replaces it.")
        case .byHand where loginItemRegistered:
            return .confirm(title: "Stop the server started by hand?",
                            message: "\(variant.hostExecutableName) (pid \(pid)) was started by hand; \(shells) will end. The login item then starts \(variant.hostExecutableName).",
                            button: "Stop Server")
        default:
            guard runningShells > 0 else { return .stopNow }
            return .confirm(title: ServerControl.stopQuestion(runningShells: runningShells),
                            message: "\(variant.hostExecutableName) (pid \(pid)) ends every shell it serves. Start Server starts it again.",
                            button: "Stop Server")
        }
    }
}

/// What Start Server says when it can't start anything.
public enum StartServerMessage {
    public static func text(for plan: ServerControl.StartPlan, registration: AgentRegistration) -> String? {
        switch plan {
        case .alreadyRunning, .kickstart: nil
        case .notRegistered:
            registration == .requiresApproval
                ? "Allow belfry-host in System Settings → Login Items, then start it."
                : "Turn on Run belfry-host at login to start the server."
        case .unknown: "Can't ask launchd about belfry-host's login item."
        }
    }
}
#endif
