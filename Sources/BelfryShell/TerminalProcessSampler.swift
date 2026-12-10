// TerminalProcessSampler.swift

import BelfryProtocol
import BelfryServer

/// One reading of what runs in a terminal's foreground, and where.
public struct TerminalProcessSample: Sendable, Equatable {
    public var foregroundPid: Int32?
    public var workingDirectory: String?

    public init(foregroundPid: Int32? = nil, workingDirectory: String? = nil) {
        self.foregroundPid = foregroundPid
        self.workingDirectory = workingDirectory
    }
}

/// Reads a terminal's foreground process and its working directory. Called on the PTY's own
/// queue while its master is open, so it must be quick and must not block.
public protocol TerminalProcessSampler: Sendable {
    func sample(master: Int32, shell: Int32) -> TerminalProcessSample
}

/// The kernel's answer: the foreground process group of the PTY and its leader's folder, or the
/// shell's folder when the leader's can't be read (another user's process, as under `sudo`).
public struct SystemTerminalProcessSampler: TerminalProcessSampler {
    public init() {}

    public func sample(master: Int32, shell: Int32) -> TerminalProcessSample {
        let group = ForegroundProcess.group(ofTerminal: master)
        let directory = group.flatMap(ForegroundProcess.workingDirectory(of:)) ?? ForegroundProcess.workingDirectory(of: shell)
        return TerminalProcessSample(foregroundPid: group, workingDirectory: directory)
    }
}

/// When a terminal's foreground process and folder are read: once its output has been quiet for
/// `quietDelay`, and every `interval` while a client is attached. Only changes are sent.
public struct ProcessSampling: Sendable {
    public var quietDelay: Duration
    public var interval: Duration
    public var sampler: any TerminalProcessSampler
    public var clock: any DataClock

    public init(quietDelay: Duration = .milliseconds(500), interval: Duration = .seconds(2),
                sampler: any TerminalProcessSampler = SystemTerminalProcessSampler(),
                clock: any DataClock = ContinuousDataClock()) {
        self.quietDelay = quietDelay
        self.interval = interval
        self.sampler = sampler
        self.clock = clock
    }
}
