// ServerControl.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// Stops a running belfry-host by pid. Called only after a person confirmed it (or passed
/// `--yes`).
public protocol ServerStopper: Sendable {
    func stop(pid: Int32) throws
}

/// SIGTERM: belfry-host ends its shells, closes its listeners and exits 0, so its LaunchAgent
/// (`KeepAlive = { SuccessfulExit = false }`) leaves it stopped.
public struct SignalStopper: ServerStopper {
    public init() {}

    public func stop(pid: Int32) throws {
        guard pid > 1 else { throw POSIXError(.ESRCH) }
        guard kill(pid, SIGTERM) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
    }
}

/// The default outside the executables and the app: tests opt in to signalling.
public struct RefusingStopper: ServerStopper {
    public init() {}

    public func stop(pid: Int32) throws {
        throw LocalTierError.failed("this build can't stop a server")
    }
}

/// Start and stop, shared by `belfry server` and Belfry.app.
public enum ServerControl {
    /// How long a stop or a start waits for the socket to go quiet or answer: 50 × 200 ms.
    public static let attempts = 50
    public static let interval = Duration.milliseconds(200)

    /// The pid answering on `client`'s socket: nil when nothing answers, 0 when something does but
    /// its status can't be read (never mistaken for a stopped server or a known pid).
    public static func answeringPID(_ client: any LocalTierClient) async -> Int32? {
        do {
            return try await client.serverStatus().pid
        } catch let error as LocalTierError {
            if case .unavailable = error { return nil }
            return 0
        } catch {
            return 0
        }
    }

    /// SIGTERM to `pid` once it is still the one answering, then waits until nothing answers.
    /// False when another server answers instead or it is still answering at the end.
    public static func stop(pid: Int32, stopper: any ServerStopper, answering: @Sendable () async -> Int32?,
                            pause: @Sendable (Duration) async throws -> Void) async throws -> StopResult {
        guard await answering() == pid else { return .changed }
        try stopper.stop(pid: pid)
        for _ in 0..<attempts {
            if await answering() == nil { return .stopped }
            try await pause(interval)
        }
        return await answering() == nil ? .stopped : .stillAnswering
    }

    public enum StopResult: Sendable, Equatable {
        case stopped
        /// Another pid (or none) answered before the signal: nothing was sent.
        case changed
        case stillAnswering
    }

    /// What `start` does, from the socket and launchd.
    public enum StartPlan: Sendable, Equatable {
        case alreadyRunning(pid: Int32)
        /// The login item's job is loaded: kickstart it.
        case kickstart
        /// launchd has no such job: the login item isn't registered (or not allowed yet).
        case notRegistered
        /// launchd couldn't be asked; nothing is tried on a guess.
        case unknown
    }

    public static func startPlan(answeringPID: Int32?, job: LaunchdJob) -> StartPlan {
        if let answeringPID { return .alreadyRunning(pid: answeringPID) }
        switch job {
        case .loaded: return .kickstart
        case .notLoaded: return .notRegistered
        case .unknown: return .unknown
        }
    }

    public static func notRegisteredMessage(_ variant: BelfryVariant) -> String {
        "\(variant.launchAgentLabel) isn't registered: turn on \u{201C}Run belfry-host at login\u{201D} in \(variant.displayName).app's Settings, or run \(variant.hostExecutableName) by hand"
    }

    /// The running agent terminal the caller runs inside: one whose pid is in `lineage` (the
    /// caller and its parents), or the one `ownID` (`BELFRY_TERMINAL_ID`) names.
    public static func agentTerminal(lineage: [Int32], ownID: String?, terminals: [TerminalInfo]) -> TerminalInfo? {
        let lineage = Set(lineage)
        return terminals.first { terminal in
            terminal.state == .running && terminal.purpose == .agent
                && (terminal.pid.map(lineage.contains) == true || (ownID != nil && terminal.id == ownID))
        }
    }

    /// Asked before stopping a server that runs shells.
    public static func stopQuestion(runningShells: Int) -> String {
        "Stop the server? " + (runningShells == 1 ? "1 running shell will end." : "\(runningShells) running shells will end.")
    }
}
