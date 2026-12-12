// GitDiffTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
@testable import BelfrySystem
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

private func diffError(_ body: () async throws(DataError) -> GitDiff) async -> DataError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error
    }
}

@Suite(.timeLimit(.minutes(1))) struct GitDiffTests {
    @Test func stagedUnstagedAndUntrackedFilesDiffThroughTheRunner() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        // A file literally named `*.txt`: with literal pathspecs it names only itself.
        fixture.write("repo/*.txt", "star\n")
        try fixture.run(["add", "--", ":(literal)*.txt"])
        try fixture.run(["commit", "-q", "-m", "star"])
        fixture.write("repo/a.txt", "a2\n")
        try fixture.run(["add", "a.txt"])
        fixture.write("repo/a.txt", "a3\n")
        fixture.write("repo/with space.txt", "s2\n")
        fixture.write("repo/sub/new file.txt", "u1\nu2\n")
        let scanner = fixture.scanner()
        let path = fixture.root + "/repo/sub"

        let staged = try await scanner.diff(GitDiffParams(file: "a.txt", staged: true), from: path)
        #expect(staged.truncated == false && staged.binary == false)
        #expect(staged.text?.contains("-a\n+a2\n") == true)
        let unstaged = try await scanner.diff(GitDiffParams(file: "a.txt"), from: path)
        #expect(unstaged.text?.contains("-a2\n+a3\n") == true)
        let spaced = try await scanner.diff(GitDiffParams(file: "with space.txt"), from: path)
        #expect(spaced.text?.contains("+++ b/with space.txt") == true && spaced.text?.hasSuffix("-s\n+s2\n") == true)

        let untracked = try await scanner.diff(GitDiffParams(file: "sub/new file.txt"), from: path)
        let untrackedText = try #require(untracked.text)
        #expect(untrackedText.contains("new file mode 100644\n") && untrackedText.contains("--- /dev/null\n"))
        #expect(untrackedText.hasSuffix("@@ -0,0 +1,2 @@\n+u1\n+u2\n"))
        #expect(try await scanner.diff(GitDiffParams(file: "sub/new file.txt", staged: true), from: path) == GitDiff(text: ""))

        #expect(try await scanner.diff(GitDiffParams(file: "b.txt"), from: path) == GitDiff(text: ""))
        #expect(try await scanner.diff(GitDiffParams(file: "*.txt"), from: path) == GitDiff(text: ""))
        #expect(await diffError { () async throws(DataError) in try await scanner.diff(GitDiffParams(file: "gone.txt"), from: path) }?.code == .notFound)
        #expect(await diffError { () async throws(DataError) in try await scanner.diff(GitDiffParams(file: "sub"), from: path) } == nil)
        try fixture.home.folder("repo/fresh")
        fixture.write("repo/fresh/x.txt", "")
        #expect(await diffError { () async throws(DataError) in try await scanner.diff(GitDiffParams(file: "fresh"), from: path) }?.code == .badParams)
        #expect(await diffError { () async throws(DataError) in try await scanner.diff(GitDiffParams(file: "a.txt"), from: fixture.root) }?.code == .notFound)
        #expect(!FileManager.default.fileExists(atPath: fixture.root + "/repo/.git/index.lock"))
    }

    @Test func aRenameIsPairedWithItsOrigin() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        try fixture.run(["mv", "b.txt", "c d.txt"])
        let scanner = fixture.scanner()
        let path = fixture.root + "/repo"
        let paired = try #require(try await scanner.diff(GitDiffParams(file: "c d.txt", staged: true, origPath: "b.txt"), from: path).text)
        #expect(paired.contains("similarity index 100%\nrename from b.txt\nrename to c d.txt\n"))
        let alone = try #require(try await scanner.diff(GitDiffParams(file: "c d.txt", staged: true), from: path).text)
        #expect(alone.contains("new file mode") && !alone.contains("rename from"))
    }

    @Test func binaryFilesAreFlaggedWithoutText() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        #expect(FileManager.default.createFile(atPath: fixture.root + "/repo/blob.bin", contents: Data([0, 1, 2, 0, 3])))
        try fixture.run(["add", "blob.bin"])
        try fixture.run(["commit", "-q", "-m", "blob"])
        #expect(FileManager.default.createFile(atPath: fixture.root + "/repo/blob.bin", contents: Data([0, 9, 9, 0, 3])))
        #expect(FileManager.default.createFile(atPath: fixture.root + "/repo/new.bin", contents: Data([0x7f, 0, 0, 1])))
        let scanner = fixture.scanner()
        let path = fixture.root + "/repo"
        #expect(try await scanner.diff(GitDiffParams(file: "blob.bin"), from: path) == GitDiff(text: nil, binary: true))
        #expect(try await scanner.diff(GitDiffParams(file: "new.bin"), from: path) == GitDiff(text: nil, binary: true))
    }

    @Test func largeDiffsAreCutAtALineEndWithinTheCap() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        let line = String(repeating: "x", count: 99) + "\n"
        fixture.write("repo/a.txt", String(repeating: line, count: 4_000))
        fixture.write("repo/big.txt", String(repeating: line, count: 4_000))
        let scanner = fixture.scanner()
        let path = fixture.root + "/repo"
        for file in ["a.txt", "big.txt"] {
            let diff = try await scanner.diff(GitDiffParams(file: file), from: path)
            let text = try #require(diff.text)
            #expect(diff.truncated && !diff.binary)
            #expect(text.utf8.count <= GitService.maxDiffBytes && text.utf8.count > GitService.maxDiffBytes - 200)
            #expect(text.hasSuffix("+" + line))
        }
        fixture.write("repo/small.txt", line)
        #expect(try await scanner.diff(GitDiffParams(file: "small.txt"), from: path).truncated == false)
    }

    @Test func pathsThatLeaveTheRepositoryAreRefused() async throws {
        for bad in ["", "/etc/passwd", "../x", "sub/../../x", "a//b", "dir/", "./a.txt", ".git/config", "sub/.GIT/HEAD",
                    "a\0b", String(repeating: "a", count: FilesService.maxPathBytes + 1)] {
            #expect(!GitDiffParams.isRelativePath(bad), "\(bad.debugDescription)")
        }
        for good in ["a.txt", "sub/new file.txt", "*.txt", "..a", "a..", ".gitignore", "x/.github/y", "~user"] {
            #expect(GitDiffParams.isRelativePath(good), "\(good)")
        }

        let fixture = try GitFixture()
        try fixture.makeRepository()
        try fixture.home.folder("outside")
        fixture.write("outside/secret.txt", "secret\n")
        let repo = fixture.root + "/repo"
        try FileManager.default.createSymbolicLink(atPath: repo + "/escape", withDestinationPath: fixture.root + "/outside")
        try FileManager.default.createSymbolicLink(atPath: repo + "/sub/up", withDestinationPath: "../..")
        try FileManager.default.createSymbolicLink(atPath: repo + "/leak.txt", withDestinationPath: fixture.root + "/outside/secret.txt")
        let scanner = fixture.scanner()
        for escaping in ["escape/secret.txt", "sub/up/outside/secret.txt", "escape/missing/deeper.txt"] {
            let error = await diffError { () async throws(DataError) in try await scanner.diff(GitDiffParams(file: escaping), from: repo) }
            #expect(error?.code == .badParams, "\(escaping)")
        }
        let renamedFromOutside = await diffError { () async throws(DataError) in
            try await scanner.diff(GitDiffParams(file: "a.txt", staged: true, origPath: "escape/secret.txt"), from: repo)
        }
        #expect(renamedFromOutside?.code == .badParams)
        // A symlink itself is diffed as git stores it: its target, never the target's contents.
        let leak = try #require(try await scanner.diff(GitDiffParams(file: "leak.txt"), from: repo).text)
        #expect(leak.contains("new file mode 120000") && leak.contains("+" + fixture.root + "/outside/secret.txt"))
        #expect(!leak.contains("+secret"))
    }

    @Test func everyDiffIsHardenedArgvAndFailuresBecomeRequestErrors() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        fixture.write("repo/new.txt", "n\n")
        let toplevel = fixture.real + "/repo"
        func scanner(_ answer: @escaping @Sendable (CommandSpec) -> Result<CommandResult, CommandError>) -> (GitScanner, ScriptedRunner) {
            let runner = ScriptedRunner { command in
                if command.arguments.contains("--show-toplevel") {
                    return .success(CommandResult(outcome: .exited(0), stdout: Data((toplevel + "\n").utf8)))
                }
                return answer(command)
            }
            return (GitScanner(runner: runner, home: "/Users/u", git: { "/opt/dev/usr/bin/git" }, now: { Date() }, timeout: .seconds(10)), runner)
        }

        let (staged, stagedRunner) = scanner { _ in .success(CommandResult(outcome: .exited(0), stdout: Data("diff --git a/x b/x\n".utf8))) }
        #expect(try await staged.diff(GitDiffParams(file: "c d.txt", staged: true, origPath: "-x"), from: toplevel + "/sub").text == "diff --git a/x b/x\n")
        let stagedCommand = try #require(stagedRunner.commands.last)
        #expect(stagedCommand.arguments == GitScanner.globalArguments + [
            "--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--cached", "-M", "--", "c d.txt", "-x"])
        #expect(stagedCommand.workingDirectory == toplevel && stagedCommand.stdoutLimit == GitService.maxDiffBytes)
        #expect(stagedCommand.environment["GIT_PAGER"] == "cat" && stagedCommand.environment.count == 7)
        #expect(stagedRunner.commands.first?.workingDirectory == toplevel + "/sub")

        // An untracked file: no change against the index, not listed, then against /dev/null.
        let (untracked, untrackedRunner) = scanner { command in
            command.arguments.contains("--no-index")
                ? .success(CommandResult(outcome: .exited(1), stdout: Data("+n\n".utf8), stdoutBytes: 3))
                : .success(CommandResult(outcome: .exited(0)))
        }
        #expect(try await untracked.diff(GitDiffParams(file: "new.txt"), from: toplevel).text == "+n\n")
        #expect(untrackedRunner.commands.dropFirst().map { Array($0.arguments.dropFirst(GitScanner.globalArguments.count)) } == [
            ["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--", "new.txt"],
            ["--literal-pathspecs", "ls-files", "-z", "--cached", "--", "new.txt"],
            ["--literal-pathspecs", "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color", "--", "/dev/null", "new.txt"],
        ])

        func code(_ result: Result<CommandResult, CommandError>) async -> DataError? {
            let (failing, _) = scanner { _ in result }
            return await diffError { () async throws(DataError) in try await failing.diff(GitDiffParams(file: "new.txt"), from: toplevel) }
        }
        #expect(await code(.success(CommandResult(outcome: .timedOut)))?.code == .timedOut)
        #expect(await code(.failure(.spawnFailed(ENOENT)))?.code == .notFound)
        #expect(await code(.failure(.interrupted))?.code == .failed)
        let quoting = await code(.success(CommandResult(outcome: .exited(128), stderr: Data("fatal: bad 'new.txt'\n".utf8))))
        #expect(quoting == DataError(code: .failed, message: "git diff failed"))
        // --no-index's own errors exit 1 with nothing on stdout.
        let (noIndex, _) = scanner { command in
            command.arguments.contains("--no-index")
                ? .success(CommandResult(outcome: .exited(1), stderr: Data("error: Could not access 'new.txt'\n".utf8)))
                : .success(CommandResult(outcome: .exited(0)))
        }
        let noIndexError = await diffError { () async throws(DataError) in try await noIndex.diff(GitDiffParams(file: "new.txt"), from: toplevel) }
        #expect(noIndexError == DataError(code: .failed, message: "git diff failed"))
        // A deadline in a folder macOS guards is a permission prompt on the server's screen.
        let guarded = GitScanner(runner: ScriptedRunner { _ in .success(CommandResult(outcome: .timedOut)) }, home: "/Users/u",
                                 git: { "/opt/dev/usr/bin/git" }, now: { Date() }, timeout: .seconds(10))
        let prompt = await diffError { () async throws(DataError) in try await guarded.diff(GitDiffParams(file: "a"), from: "/Users/u/Documents/r") }
        #expect(prompt == DataError(code: .timedOut, message: GitScanner.permissionMessage))
        let noGit = GitScanner(runner: ScriptedRunner { _ in .success(CommandResult(outcome: .exited(0))) }, home: "/Users/u",
                               git: { nil }, now: { Date() }, timeout: .seconds(10))
        #expect(await diffError { () async throws(DataError) in try await noGit.diff(GitDiffParams(file: "a"), from: toplevel) }?.code == .failed)
    }

    @Test func cancellingADiffInterruptsGit() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        let toplevel = fixture.real + "/repo"
        let runner = BlockingDiffRunner(toplevel: toplevel)
        let scanner = GitScanner(runner: runner, home: fixture.root, git: { "/opt/dev/usr/bin/git" }, now: { Date() }, timeout: .seconds(10))
        let task = Task { try await scanner.diff(GitDiffParams(file: "a.txt"), from: toplevel) }
        await runner.started.first { _ in true }
        task.cancel()
        let result = await task.result
        #expect((try? result.get()) == nil)
        #expect(await runner.cancelled.first { _ in true } != nil)
    }
}

/// Answers `rev-parse` at once and holds `diff` until the task is cancelled, as a runner killing
/// its child does.
final class BlockingDiffRunner: CommandRunner, @unchecked Sendable {
    let toplevel: String
    let started: AsyncStream<Void>
    let cancelled: AsyncStream<Void>
    private let startedContinuation: AsyncStream<Void>.Continuation
    private let cancelledContinuation: AsyncStream<Void>.Continuation

    init(toplevel: String) {
        self.toplevel = toplevel
        (started, startedContinuation) = AsyncStream<Void>.makeStream()
        (cancelled, cancelledContinuation) = AsyncStream<Void>.makeStream()
    }

    func run(_ command: CommandSpec) async throws(CommandError) -> CommandResult {
        if command.arguments.contains("--show-toplevel") {
            return CommandResult(outcome: .exited(0), stdout: Data((toplevel + "\n").utf8))
        }
        let (never, _) = AsyncStream<Void>.makeStream()
        startedContinuation.yield()
        await withTaskCancellationHandler {
            for await _ in never {}
        } onCancel: { [cancelledContinuation] in
            cancelledContinuation.yield()
        }
        return CommandResult(outcome: .interrupted)
    }

    func stream(_ command: CommandSpec, onLine: @escaping @Sendable (CommandOutputLine) -> Void) async throws(CommandError) -> CommandResult {
        try await run(command)
    }

    func stop() async {}
}

/// `diff` end to end through `BelfryClient` over pinned mutual TLS, with real git.
@Suite(.timeLimit(.minutes(1))) struct GitDiffEndToEndTests {
    @Test func aPairedDeviceAsksForDiffsOnItsStatusSubscription() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        fixture.write("repo/a.txt", "a2\n")
        try fixture.run(["add", "a.txt"])
        fixture.write("repo/b.txt", "b2\n")
        fixture.write("repo/new.txt", "n\n")
        let service = GitDataService(runner: ProcessCommandRunner(), home: fixture.root, clock: ManualDataClock(),
                                     watchers: ManualWatchers().factory, git: { GitExecutable.locate() }, now: { Date() })
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: DataHub(services: [service], clock: ManualDataClock())) { server in
            let connection = try await server.client(book).dataConnection()
            let status = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                        topic: GitService.statusTopic, params: GitStatusParams(path: "~/repo/sub"),
                                                        as: GitStatusUpdate.self)
            func diff(_ params: GitDiffParams) async throws -> GitDiff {
                try await status.request(GitService.Request.diff, params: params, as: GitDiff.self)
            }
            #expect(try await diff(GitDiffParams(file: "a.txt", staged: true)).text?.contains("+a2\n") == true)
            #expect(try await diff(GitDiffParams(file: "b.txt")).text?.contains("+b2\n") == true)
            #expect(try await diff(GitDiffParams(file: "new.txt")).text?.contains("+n\n") == true)

            // `staged` may be left out.
            let raw = try await status.request(DataRequest(name: GitService.Request.diff, params: .object(["file": .string("b.txt")])))
            #expect(try raw.decode(GitDiff.self).text?.contains("+b2\n") == true)

            func failure(_ name: String, _ params: JSONValue?) async -> DataErrorCode? {
                do {
                    _ = try await status.request(DataRequest(name: name, params: params))
                } catch let BelfryDataError.requestFailed(error) {
                    return error.code
                } catch {
                    return .other("\(error)")
                }
                return nil
            }
            #expect(await failure("blame", .object(["file": .string("a.txt")])) == .unknownRequest)
            #expect(await failure(GitService.Request.diff, nil) == .badParams)
            #expect(await failure(GitService.Request.diff, .object(["file": .string("../outside")])) == .badParams)
            #expect(await failure(GitService.Request.diff, .object(["file": .string(fixture.root + "/repo/a.txt")])) == .badParams)
            #expect(await failure(GitService.Request.diff, .object(["file": .string("a.txt"), "staged": .string("yes")])) == .badParams)
            #expect(await failure(GitService.Request.diff, .object(["file": .string("gone.txt")])) == .notFound)
            await status.close()
            connection.close()
        }
    }
}
#endif
