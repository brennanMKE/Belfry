// ProcessCommandRunner.swift

import BelfryProtocol
import BelfryPTYShim
import BelfryServer
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// The `CommandRunner` belfry-host gives its data services: `posix_spawn` without a PTY through
/// the BelfryPTYShim, each child in its own session and process group with no inherited fds.
/// Logs only the executable's name, the outcome, the duration and byte counts; never arguments,
/// the environment or output.
public final class ProcessCommandRunner: CommandRunner {
    private struct State {
        var children: [ObjectIdentifier: CommandProcess] = [:]
        var stopping = 0
    }

    private let state = Mutex(State())
    private var logger: Logger { BelfryLogging.logger("CommandRunner") }

    public init() {}

    public func run(_ command: CommandSpec) async throws(CommandError) -> CommandResult {
        try await execute(command, onLine: nil)
    }

    public func stream(_ command: CommandSpec,
                       onLine: @escaping @Sendable (CommandOutputLine) -> Void) async throws(CommandError) -> CommandResult {
        try await execute(command, onLine: onLine)
    }

    public func stop() async {
        let live = state.withLock { state in
            state.stopping += 1
            return Array(state.children.values)
        }
        if !live.isEmpty {
            logger.notice("stopping \(live.count, privacy: .public) commands")
        }
        for process in live { process.interrupt() }
        for process in live { _ = await process.result() }
        // Each child's own call removes it only when its task next runs; a reaped child is not running.
        state.withLock { state in
            for process in live { state.children.removeValue(forKey: ObjectIdentifier(process)) }
            state.stopping -= 1
        }
    }

    /// The children running now.
    public var runningCount: Int { state.withLock { $0.children.count } }

    private func execute(_ command: CommandSpec,
                         onLine: (@Sendable (CommandOutputLine) -> Void)?) async throws(CommandError) -> CommandResult {
        try Self.validate(command)
        guard !Task.isCancelled else { throw .interrupted }
        // Spawning under the lock means `stop()` never misses a child started alongside it.
        let process = try state.withLock { state throws(CommandError) -> CommandProcess in
            guard state.stopping == 0 else { throw .interrupted }
            let process = try CommandProcess(command, onLine: onLine)
            state.children[ObjectIdentifier(process)] = process
            return process
        }
        let result = await withTaskCancellationHandler {
            await process.result()
        } onCancel: {
            process.interrupt()
        }
        _ = state.withLock { $0.children.removeValue(forKey: ObjectIdentifier(process)) }
        let name = (command.executable as NSString).lastPathComponent
        let milliseconds = result.duration.components.seconds * 1000 + result.duration.components.attoseconds / 1_000_000_000_000_000
        logger.info("""
            \(name, privacy: .public) \(String(describing: result.outcome), privacy: .public) in \
            \(milliseconds, privacy: .public) ms, \(result.stdoutBytes, privacy: .public)+\(result.stderrBytes, privacy: .public) bytes
            """)
        return result
    }

    static func validate(_ command: CommandSpec) throws(CommandError) {
        guard command.executable.hasPrefix("/") else { throw .invalidCommand("the executable must be an absolute path") }
        guard command.workingDirectory.hasPrefix("/") else {
            throw .invalidCommand("the working directory must be an absolute path")
        }
        let strings = [command.executable, command.workingDirectory] + command.arguments
            + command.environment.keys + command.environment.values
        guard !strings.contains(where: { $0.utf8.contains(0) }) else { throw .invalidCommand("a NUL byte") }
        guard !command.environment.keys.contains(where: { $0.isEmpty || $0.contains("=") }) else {
            throw .invalidCommand("an environment name is empty or holds '='")
        }
        guard command.stdoutLimit >= 0, command.stderrLimit >= 0 else { throw .invalidCommand("a negative limit") }
        if let timeout = command.timeout, timeout <= .zero { throw .invalidCommand("a timeout that isn't positive") }
    }
}

/// One spawned command. Everything after the spawn runs on one serial queue, so no fd is read
/// after it is closed and no pid is signalled after it is reaped.
final class CommandProcess: @unchecked Sendable {
    let pid: pid_t
    private let command: CommandSpec
    private let onLine: (@Sendable (CommandOutputLine) -> Void)?
    private let started = ContinuousClock.now
    private let queue = DispatchQueue(label: "Belfry.CommandProcess")
    private let stdoutFD: Int32
    private let stderrFD: Int32
    /// The exit watch for `pid` (NOTE_EXIT or a pidfd), or -1 when the child was already exiting at the spawn.
    private let exitQueue: Int32

    private var stdoutSource: (any DispatchSourceRead)?
    private var stderrSource: (any DispatchSourceRead)?
    private var exitSource: (any DispatchSourceRead)?
    private var timer: (any DispatchSourceTimer)?
    private var stdout = Data()
    private var stderr = Data()
    private var stdoutBytes = 0
    private var stderrBytes = 0
    private var stdoutTruncated = false
    private var stderrTruncated = false
    /// `stream`: the line being read, and whether it was cut (the rest is skipped to its newline).
    private var line = Data()
    private var lineCut = false
    /// Why the runner killed it, which wins over the wait status.
    private var killReason: CommandOutcome?
    private var finalResult: CommandResult?
    private var waiters: [CheckedContinuation<CommandResult, Never>] = []

    init(_ command: CommandSpec, onLine: (@Sendable (CommandOutputLine) -> Void)?) throws(CommandError) {
        var pid: pid_t = 0
        var out: Int32 = -1
        var err: Int32 = -1
        var exitQueue: Int32 = -1
        let argv = ([command.executable] + command.arguments).map { strdup($0) } + [nil]
        let envp = command.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let code = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer in
                belfry_command_spawn(command.executable, argvBuffer.baseAddress, envpBuffer.baseAddress,
                                     command.workingDirectory, &pid, &out, &err, &exitQueue)
            }
        }
        guard code == 0 else { throw .spawnFailed(code) }
        for fd in [out, err] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        self.pid = pid
        self.command = command
        self.onLine = onLine
        stdoutFD = out
        stderrFD = err
        self.exitQueue = exitQueue
        queue.async { self.start() }
    }

    /// The result, once the child is reaped and its pipes closed; may be awaited more than once.
    func result() async -> CommandResult {
        await withCheckedContinuation { continuation in
            queue.async {
                if let result = self.finalResult {
                    continuation.resume(returning: result)
                } else {
                    self.waiters.append(continuation)
                }
            }
        }
    }

    /// Kills the process group; the result is `interrupted`.
    func interrupt() {
        queue.async { self.kill(.interrupted) }
    }

    // MARK: - Queue only

    private func start() {
        stdoutSource = readSource(stdoutFD, isStdout: true)
        stderrSource = readSource(stderrFD, isStdout: false)
        if let timeout = command.timeout {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let (seconds, attoseconds) = timeout.components
            let nanoseconds = seconds >= Int64.max / 1_000_000_000
                ? Int64.max : seconds * 1_000_000_000 + attoseconds / 1_000_000_000
            timer.schedule(deadline: .now() + .nanoseconds(Int(clamping: nanoseconds)))
            timer.setEventHandler { [weak self] in self?.kill(.timedOut) }
            self.timer = timer
            timer.resume()
        }
        guard exitQueue >= 0 else {
            collect()
            return
        }
        let exit = DispatchSource.makeReadSource(fileDescriptor: exitQueue, queue: queue)
        exit.setEventHandler { [weak self] in self?.collect() }
        exit.setCancelHandler { [exitQueue] in close(exitQueue) }
        exitSource = exit
        exit.resume()
        #if canImport(Darwin)
        // The kqueue was registered after the spawn: a child that had already exited may not
        // trigger it, so look once without reaping. (A pidfd is readable for an exited child.)
        var info = siginfo_t()
        if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == pid {
            collect()
        }
        #endif
    }

    private func readSource(_ fd: Int32, isStdout: Bool) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(isStdout: isStdout) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    /// Reads until the pipe would block; cancels its source at end of file.
    private func drain(isStdout: Bool) {
        guard let source = isStdout ? stdoutSource : stderrSource else { return }
        let fd = isStdout ? stdoutFD : stderrFD
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = SystemCall.read(fd, &buffer, buffer.count)
            if count > 0 {
                take(buffer[0..<count], isStdout: isStdout)
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return }
            source.cancel()
            if isStdout { stdoutSource = nil } else { stderrSource = nil }
            return
        }
    }

    private func take(_ chunk: ArraySlice<UInt8>, isStdout: Bool) {
        if isStdout {
            stdoutBytes += chunk.count
            if onLine != nil {
                split(chunk)
            } else {
                keep(chunk, in: &stdout, limit: command.stdoutLimit, truncated: &stdoutTruncated)
            }
        } else {
            stderrBytes += chunk.count
            keep(chunk, in: &stderr, limit: command.stderrLimit, truncated: &stderrTruncated)
        }
    }

    private func keep(_ chunk: ArraySlice<UInt8>, in buffer: inout Data, limit: Int, truncated: inout Bool) {
        let room = max(0, limit - buffer.count)
        if chunk.count <= room {
            buffer.append(contentsOf: chunk)
            return
        }
        buffer.append(contentsOf: chunk.prefix(room))
        truncated = true
        if onLine == nil { kill(.outputCapped) }
    }

    private func split(_ chunk: ArraySlice<UInt8>) {
        var rest = chunk
        while !rest.isEmpty {
            let newline = rest.firstIndex(of: 0x0A)
            let segment = rest[rest.startIndex..<(newline ?? rest.endIndex)]
            if !lineCut {
                let room = command.stdoutLimit - line.count
                if segment.count > room {
                    line.append(contentsOf: segment.prefix(room))
                    lineCut = true
                } else {
                    line.append(contentsOf: segment)
                }
            }
            guard let newline else { return }
            emitLine()
            rest = rest[(newline + 1)...]
        }
    }

    private func emitLine() {
        if lineCut { stdoutTruncated = true }
        onLine?(CommandOutputLine(bytes: line, truncated: lineCut))
        line = Data()
        lineCut = false
    }

    private func kill(_ reason: CommandOutcome) {
        guard finalResult == nil, killReason == nil else { return }
        killReason = reason
        _ = SystemCall.kill(-pid, SIGKILL)
        _ = SystemCall.kill(pid, SIGKILL)
    }

    /// The child has exited (or is exiting) and is not yet reaped, so its pid and process group
    /// can't have been reused: kill whatever else is left in the group, reap, read what the pipes
    /// still hold and finish.
    private func collect() {
        guard finalResult == nil else { return }
        _ = SystemCall.kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { status = 0; break }
        }
        drain(isStdout: true)
        drain(isStdout: false)
        if onLine != nil, !line.isEmpty || lineCut { emitLine() }
        let outcome: CommandOutcome
        if let killReason {
            outcome = killReason
        } else if status & 0x7f == 0 {
            outcome = .exited((status >> 8) & 0xff)
        } else {
            outcome = .signaled(status & 0x7f)
        }
        let result = CommandResult(outcome: outcome, stdout: stdout, stderr: stderr, stdoutTruncated: stdoutTruncated,
                                   stderrTruncated: stderrTruncated, stdoutBytes: stdoutBytes, stderrBytes: stderrBytes,
                                   duration: started.duration(to: .now))
        finalResult = result
        stdout = Data()
        stderr = Data()
        stdoutSource?.cancel()
        stderrSource?.cancel()
        exitSource?.cancel()
        timer?.cancel()
        stdoutSource = nil
        stderrSource = nil
        exitSource = nil
        timer = nil
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(returning: result) }
    }
}
