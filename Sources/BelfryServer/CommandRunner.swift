// CommandRunner.swift

import Foundation

/// One command for a `CommandRunner`: an absolute executable and its arguments, never a shell
/// line. Nothing is inherited from the host: the environment and working directory are exactly
/// these. Services build it from parameters they validated; a client never supplies an argv.
public struct CommandSpec: Sendable, Equatable {
    /// An absolute path; no PATH search.
    public var executable: String
    /// argv[1...]; argv[0] is `executable`. Each is one argv element, passed as is.
    public var arguments: [String]
    public var environment: [String: String]
    /// Must exist; the spawn fails otherwise.
    public var workingDirectory: String
    /// The process group is killed when it passes; nil for none (a stream ended by cancelling).
    public var timeout: Duration?
    /// `run`: stdout bytes kept; reaching it kills the run (`outputCapped`). `stream`: the
    /// longest line passed on; longer lines are cut and marked truncated.
    public var stdoutLimit: Int
    /// stderr bytes kept. `run`: reaching it kills the run. `stream`: the rest is discarded.
    public var stderrLimit: Int

    public static let defaultStdoutLimit = 1 << 20
    public static let defaultStderrLimit = 64 << 10

    public init(executable: String, arguments: [String] = [], environment: [String: String] = [:],
                workingDirectory: String = "/", timeout: Duration? = nil,
                stdoutLimit: Int = CommandSpec.defaultStdoutLimit, stderrLimit: Int = CommandSpec.defaultStderrLimit) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.stdoutLimit = stdoutLimit
        self.stderrLimit = stderrLimit
    }
}

/// How a command ended.
public enum CommandOutcome: Sendable, Equatable {
    /// It exited by itself with this status.
    case exited(Int32)
    /// A signal the runner didn't send ended it.
    case signaled(Int32)
    /// The runner killed it at its deadline.
    case timedOut
    /// The runner killed it once its output reached a limit (`run` only).
    case outputCapped
    /// Cancelled, or killed by `CommandRunner.stop()` (a hand-off). Never retry it: a command
    /// may not be safe to run twice.
    case interrupted

    public var succeeded: Bool { self == .exited(0) }
}

public struct CommandResult: Sendable, Equatable {
    public var outcome: CommandOutcome
    /// What was kept, up to the limit; always empty for `stream`, which passes lines on instead.
    public var stdout: Data
    public var stderr: Data
    /// Output was cut: past the limit in `run`, or a line was cut in `stream`.
    public var stdoutTruncated: Bool
    public var stderrTruncated: Bool
    /// Every byte read, kept or not.
    public var stdoutBytes: Int
    public var stderrBytes: Int
    public var duration: Duration

    public init(outcome: CommandOutcome, stdout: Data = Data(), stderr: Data = Data(), stdoutTruncated: Bool = false,
                stderrTruncated: Bool = false, stdoutBytes: Int = 0, stderrBytes: Int = 0, duration: Duration = .zero) {
        self.outcome = outcome
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.stdoutBytes = stdoutBytes
        self.stderrBytes = stderrBytes
        self.duration = duration
    }
}

/// One stdout line of a `stream`, without its newline.
public struct CommandOutputLine: Sendable, Equatable {
    public var bytes: Data
    /// It was longer than `stdoutLimit` and was cut there.
    public var truncated: Bool

    public init(bytes: Data, truncated: Bool = false) {
        self.bytes = bytes
        self.truncated = truncated
    }
}

public enum CommandError: Error, Sendable, Equatable {
    /// Not an absolute executable, a NUL byte in an argument or the environment, a negative limit.
    case invalidCommand(String)
    /// An errno: a missing executable or working directory, no permission, no resources.
    case spawnFailed(Int32)
    /// Not started: the task was already cancelled or the runner is stopping.
    case interrupted
}

/// Runs bounded commands without a PTY, for data services (`git`, `/usr/bin/log`). Belfry's
/// libraries never spawn; belfry-host passes BelfryShell's implementation in, tests may pass
/// their own. Each child runs in its own process group, which every kill targets, and is always
/// reaped before its call returns. Cancelling the calling task kills it (`interrupted`).
public protocol CommandRunner: Sendable {
    /// Runs `command` to the end and returns its output, up to the limits.
    func run(_ command: CommandSpec) async throws(CommandError) -> CommandResult
    /// Runs `command`, calling `onLine` for each stdout line as it arrives, until it exits, is
    /// killed at its deadline or the task is cancelled. `onLine` runs serially on the runner's
    /// queue and must return quickly: the child is not read meanwhile. The result's stdout is
    /// empty.
    func stream(_ command: CommandSpec, onLine: @escaping @Sendable (CommandOutputLine) -> Void) async throws(CommandError) -> CommandResult
    /// Kills every running child's process group and returns once each is reaped (its call then
    /// returns `interrupted`). Commands started meanwhile are refused; afterwards the runner
    /// accepts commands again. A service calls this from `DataService.stop()`.
    func stop() async
}
