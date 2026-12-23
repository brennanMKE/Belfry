// PTYProcessTests.swift

import BelfryProtocol
@testable import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct PTYProcessTests {
    static func spawn(_ path: String, _ arguments: [String]) throws -> PTYProcess {
        try PTYProcess(path: path, arguments: arguments, environment: ["PATH=/usr/bin:/bin"],
                       workingDirectory: NSTemporaryDirectory(), grid: TerminalGrid(columns: 80, rows: 24))
    }

    /// Output and exit code; returns once the stream ends, which is after the fds are closed.
    static func run(_ process: PTYProcess) async -> (String, Int32?) {
        var output = Data()
        var code: Int32?
        var exits = 0
        for await event in process.events {
            switch event {
            case .output(let data): output.append(data)
            case .exited(let exit, _): code = exit; exits += 1
            case .paused: break
            }
        }
        return exits == 1 ? (String(decoding: output, as: UTF8.self), code) : ("", nil)
    }

    /// Open PTY masters and pipes: what a PTYProcess holds. Other suites running alongside open
    /// sockets, which this leaves out.
    static func openPTYAndPipeFDs() -> Int {
        (0..<getdtablesize()).count { fd in
            var info = stat()
            guard fstat(fd, &info) == 0 else { return false }
            let type = info.st_mode & S_IFMT
            return type == S_IFCHR || type == S_IFIFO
        }
    }

    static let cases: [(path: String, arguments: [String], output: String, code: Int32)] = [
        ("/usr/bin/true", ["true"], "", 0),
        ("/usr/bin/false", ["false"], "", 1),
        ("/bin/sh", ["sh", "-c", "true"], "", 0),
        ("/bin/sh", ["sh", "-c", "printf x"], "x", 0),
        ("/bin/sh", ["sh", "-c", "exit 3"], "", 3),
        ("/bin/sh", ["sh", "-c", "kill -9 $$"], "", 137),
    ]

    /// 200 processes that exit at once, spawned 25 at a time from concurrent tasks.
    @Test func reportsEveryImmediateExitExactlyOnce() async throws {
        let before = Self.openPTYAndPipeFDs()
        var pids: [pid_t] = []
        for round in 0..<8 {
            try await withThrowingTaskGroup(of: (pid_t, Bool).self) { group in
                for index in 0..<25 {
                    let expected = Self.cases[(round * 25 + index) % Self.cases.count]
                    group.addTask {
                        let process = try Self.spawn(expected.path, expected.arguments)
                        let (output, code) = await Self.run(process)
                        return (process.pid, output == expected.output && code == expected.code)
                    }
                }
                for try await (pid, correct) in group {
                    #expect(correct, "pid \(pid)")
                    pids.append(pid)
                }
            }
        }
        #expect(pids.count == 200)
        for pid in pids {
            var status: Int32 = 0
            #expect(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD, "pid \(pid) was not reaped")
        }
        // A leak here would be 200 or more; other suites' PTYs and pipes stay well under 100.
        #expect(Self.openPTYAndPipeFDs() - before < 100)
    }

    @Test func reportsTheExitOfAProcessThatClosedItsTerminalFirst() async throws {
        let process = try Self.spawn("/bin/sh", ["sh", "-c", "exec 0<&- 1>&- 2>&-; exit 4"])
        let (_, code) = await Self.run(process)
        #expect(code == 4)
    }

    @Test func reportsAnExecFailure() {
        #expect(throws: PTYProcess.SpawnError.self) { try Self.spawn("/nonexistent/belfry", ["belfry"]) }
    }

    @Test func failsWhenTheFolderCantBeEntered() throws {
        let folder = NSTemporaryDirectory() + "belfry-locked-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o000])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            try? FileManager.default.removeItem(atPath: folder)
        }
        let error = #expect(throws: PTYProcess.SpawnError.self) {
            try PTYProcess(path: "/bin/sh", arguments: ["sh", "-c", "pwd"], environment: ["PATH=/usr/bin:/bin"],
                           workingDirectory: folder, grid: TerminalGrid(columns: 80, rows: 24))
        }
        guard case .failed(let code) = error else { return }
        #expect(code == EACCES)
    }
}

