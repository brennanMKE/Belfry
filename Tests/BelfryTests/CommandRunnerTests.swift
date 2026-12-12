// CommandRunnerTests.swift

import BelfryPTYShim
import BelfryServer
@testable import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct CommandRunnerTests {
    static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    /// Whether `pid` (any process, not only a child) has exited, awaiting its exit watch (NOTE_EXIT
    /// or a pidfd) with a hang guard.
    static func exits(_ pid: pid_t) -> Bool {
        var queue: Int32 = -1
        guard belfry_pty_watch_exit(pid, &queue) == 0 else { return true }
        defer { close(queue) }
        var entry = pollfd(fd: queue, events: Int16(POLLIN), revents: 0)
        guard poll(&entry, 1, 10_000) == 1 else { return false }
        return belfry_exit_watch_fired(queue) == 1
    }

    /// Whether our child `pid` was reaped (no zombie left).
    static func reaped(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        return waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD && kill(pid, 0) == -1
    }

    /// Streams `command` in a task, returning that task and the first line once it arrives.
    static func startStream(_ runner: ProcessCommandRunner, _ command: CommandSpec)
        async -> (Task<CommandResult, any Error>, String?) {
        let (lines, continuation) = AsyncStream<String>.makeStream()
        let task = Task { () throws -> CommandResult in
            defer { continuation.finish() }
            return try await runner.stream(command) { continuation.yield(Self.text($0.bytes)) }
        }
        var iterator = lines.makeAsyncIterator()
        return (task, await iterator.next())
    }

    @Test func passesEachArgumentAsIsWithoutAShell() async throws {
        let runner = ProcessCommandRunner()
        let result = try await runner.run(CommandSpec(executable: "/bin/echo",
                                                      arguments: ["a  b", "$HOME", "*", "subsystem == \"x\" AND pid > 1"]))
        #expect(result.outcome == .exited(0))
        #expect(Self.text(result.stdout) == "a  b $HOME * subsystem == \"x\" AND pid > 1\n")
        #expect(result.stdoutBytes == result.stdout.count)
        #expect(!result.stdoutTruncated)
        #expect(runner.runningCount == 0)
    }

    @Test func usesOnlyTheGivenEnvironmentAndWorkingDirectory() async throws {
        let runner = ProcessCommandRunner()
        let env = try await runner.run(CommandSpec(executable: "/usr/bin/env", environment: ["LC_ALL": "C", "B": "two"]))
        #expect(Self.text(env.stdout) == "B=two\nLC_ALL=C\n")
        let resolved = try #require(realpath(NSTemporaryDirectory(), nil))
        defer { free(resolved) }
        let folder = String(cString: resolved)
        let pwd = try await runner.run(CommandSpec(executable: "/bin/pwd", arguments: ["-P"], workingDirectory: folder))
        #expect(Self.text(pwd.stdout) == folder + "\n")
    }

    @Test func reportsExitStatusSignalsAndStderr() async throws {
        let runner = ProcessCommandRunner()
        let exit = try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", "echo out; echo err >&2; exit 3"]))
        #expect(exit.outcome == .exited(3))
        #expect(Self.text(exit.stdout) == "out\n")
        #expect(Self.text(exit.stderr) == "err\n")
        let signal = try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", "kill -TERM $$"]))
        #expect(signal.outcome == .signaled(SIGTERM))
    }

    @Test func givesTheChildNoInputNoTerminalAndNoInheritedDescriptors() async throws {
        let runner = ProcessCommandRunner()
        // A socket the host holds without close-on-exec, as a listener might.
        let leaky = socket(AF_INET, streamSocketType, 0)
        #expect(leaky > 2)
        #expect(fcntl(leaky, F_GETFD) & FD_CLOEXEC == 0)
        defer { close(leaky) }
        let cat = try await runner.run(CommandSpec(executable: "/bin/cat", timeout: .seconds(20)))
        #expect(cat.outcome == .exited(0))
        #expect(cat.stdout.isEmpty)
        let fds = try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", "test -e /dev/fd/\(leaky) || echo none"]))
        #expect(Self.text(fds.stdout) == "none\n")
        let tty = try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", ": </dev/tty"]))
        #expect(tty.outcome != .exited(0))
    }

    @Test func killsARunWhoseOutputReachesItsLimit() async throws {
        let runner = ProcessCommandRunner()
        let yes = try await runner.run(CommandSpec(executable: "/usr/bin/yes", stdoutLimit: 1000))
        #expect(yes.outcome == .outputCapped)
        #expect(yes.stdout.count == 1000)
        #expect(yes.stdoutTruncated)
        #expect(yes.stdoutBytes > 1000)
        let noisy = try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", "exec /usr/bin/yes >&2"],
                                                     stderrLimit: 10))
        #expect(noisy.outcome == .outputCapped)
        #expect(Self.text(noisy.stderr) == "y\ny\ny\ny\ny\n")
        #expect(noisy.stderrTruncated)
        #expect(runner.runningCount == 0)
    }

    @Test func killsTheWholeProcessGroupAtTheDeadline() async throws {
        let runner = ProcessCommandRunner()
        let result = try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", "/bin/sleep 1000 & echo $!; wait"],
                                                      timeout: .milliseconds(300)))
        #expect(result.outcome == .timedOut)
        let grandchild = try #require(pid_t(Self.text(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(Self.exits(grandchild))
        #expect(result.duration >= .milliseconds(300))
    }

    @Test func streamsLinesAndCutsLongOnes() async throws {
        let runner = ProcessCommandRunner()
        let lines = Mutex<[CommandOutputLine]>([])
        let result = try await runner.stream(CommandSpec(executable: "/usr/bin/printf",
                                                         arguments: ["one\\nabcdefgh\\n\\nlast"], stdoutLimit: 4)) { line in
            lines.withLock { $0.append(line) }
        }
        #expect(result.outcome == .exited(0))
        #expect(result.stdout.isEmpty)
        #expect(result.stdoutTruncated)
        #expect(result.stdoutBytes == 18)
        #expect(lines.withLock { $0 } == [
            CommandOutputLine(bytes: Data("one".utf8)),
            CommandOutputLine(bytes: Data("abcd".utf8), truncated: true),
            CommandOutputLine(bytes: Data()),
            CommandOutputLine(bytes: Data("last".utf8)),
        ])
    }

    @Test func cancellingAStreamKillsAndReapsIt() async throws {
        let runner = ProcessCommandRunner()
        let (task, first) = await Self.startStream(runner, CommandSpec(executable: "/bin/sh",
                                                                       arguments: ["-c", "echo $$; exec /bin/sleep 1000"]))
        let pid = try #require(first.flatMap { pid_t($0) })
        task.cancel()
        let result = try await task.value
        #expect(result.outcome == .interrupted)
        #expect(Self.reaped(pid))
        #expect(runner.runningCount == 0)
    }

    @Test func stopInterruptsAndReapsEveryChildThenRunsAgain() async throws {
        let runner = ProcessCommandRunner()
        let command = CommandSpec(executable: "/bin/sh", arguments: ["-c", "echo $$; exec /bin/sleep 1000"])
        let (first, firstPID) = await Self.startStream(runner, command)
        let (second, secondPID) = await Self.startStream(runner, command)
        let pids = try [firstPID, secondPID].map { try #require($0.flatMap { pid_t($0) }) }
        #expect(runner.runningCount == 2)
        await runner.stop()
        #expect(runner.runningCount == 0)
        for pid in pids { #expect(Self.reaped(pid)) }
        #expect(try await first.value.outcome == .interrupted)
        #expect(try await second.value.outcome == .interrupted)
        let after = try await runner.run(CommandSpec(executable: "/usr/bin/true"))
        #expect(after.outcome == .exited(0))
    }

    @Test func refusesACommandFromAnAlreadyCancelledTask() async {
        let runner = ProcessCommandRunner()
        let task = Task { () async -> CommandError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await runner.run(CommandSpec(executable: "/usr/bin/true"))
                return nil
            } catch {
                return error as? CommandError
            }
        }
        #expect(await task.value == CommandError.interrupted)
    }

    @Test func refusesInvalidCommandsAndReportsSpawnFailures() async {
        let runner = ProcessCommandRunner()
        await #expect(throws: CommandError.invalidCommand("the executable must be an absolute path")) {
            try await runner.run(CommandSpec(executable: "git"))
        }
        await #expect(throws: CommandError.invalidCommand("a NUL byte")) {
            try await runner.run(CommandSpec(executable: "/bin/echo", arguments: ["a\u{0}b"]))
        }
        await #expect(throws: CommandError.invalidCommand("an environment name is empty or holds '='")) {
            try await runner.run(CommandSpec(executable: "/bin/echo", environment: ["A=B": "c"]))
        }
        await #expect(throws: CommandError.spawnFailed(ENOENT)) {
            try await runner.run(CommandSpec(executable: "/nonexistent/belfry"))
        }
        await #expect(throws: CommandError.spawnFailed(ENOENT)) {
            try await runner.run(CommandSpec(executable: "/bin/echo", workingDirectory: "/nonexistent/belfry"))
        }
        #expect(runner.runningCount == 0)
    }

    /// 100 commands that exit at once, from concurrent tasks: each reports exactly its own
    /// output and is reaped.
    @Test func runsManyAtOnceAndReapsEveryOne() async throws {
        let runner = ProcessCommandRunner()
        try await withThrowingTaskGroup(of: (Int, CommandResult).self) { group in
            for index in 0..<100 {
                group.addTask {
                    (index, try await runner.run(CommandSpec(executable: "/bin/sh", arguments: ["-c", "echo \(index); exit \(index % 4)"])))
                }
            }
            for try await (index, result) in group {
                #expect(result.outcome == .exited(Int32(index % 4)))
                #expect(Self.text(result.stdout) == "\(index)\n")
            }
        }
        #expect(runner.runningCount == 0)
    }
}
