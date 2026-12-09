// Launchd.swift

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

/// The launchd calls Belfry makes for its own agent, in the user's gui domain: read a job, and
/// start a loaded one that isn't running. BelfryShell's `Launchctl` runs `launchctl`; the libraries
/// only see this protocol. There is deliberately no bootstrap, bootout, enable or disable:
/// `SMAppService` alone registers the app's agent.
public protocol LaunchdControl: Sendable {
    func job(label: String) async -> LaunchdJob
    /// `launchctl kickstart gui/<uid>/<label>` (without `-k`: a running job is left alone).
    func kickstart(label: String) async throws
}

public struct LaunchdError: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// For builds and tests that can't run launchctl: every job is unknown, nothing starts.
public struct UnavailableLaunchd: LaunchdControl {
    public init() {}

    public func job(label: String) async -> LaunchdJob { .unknown }
    public func kickstart(label: String) async throws { throw LaunchdError("launchctl isn't available to this build") }
}
