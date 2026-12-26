// GitServiceTests.swift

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
import Synchronization
import Testing

private func nulJoined(_ tokens: String...) -> Data {
    Data(tokens.joined(separator: "\0").utf8)
}

private func parse(_ output: Data, maxEntries: Int = GitService.maxListEntries, bytes: Int = GitService.maxListBytes) -> GitPorcelainStatus {
    var budget = GitListBudget(bytes: bytes)
    return GitPorcelainParser.parse(output, maxEntries: maxEntries, budget: &budget)
}

private func list(_ entries: GitStatusEntry...) -> GitStatusList {
    GitStatusList(entries: entries)
}

extension GitStatusList {
    /// Without fingerprints, to compare with a list written out.
    var plain: GitStatusList {
        var list = self
        for index in list.entries.indices { list.entries[index].fingerprint = nil }
        return list
    }
}

/// A temporary repository made with the developer folder's git, isolated from the user's and the
/// system's git config.
final class GitFixture {
    let home: TemporaryHome
    let git: String

    init() throws {
        home = try TemporaryHome()
        git = try #require(GitExecutable.locate())
    }

    var root: String { home.root }
    var real: String { home.real }

    @discardableResult
    func run(_ arguments: [String], in folder: String = "repo", allowFailure: Bool = false) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: root + "/" + folder)
        process.environment = ["HOME": root, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C",
                               "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                               "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        if !allowFailure, process.terminationStatus != 0 {
            Issue.record("git \(arguments.joined(separator: " ")) failed: \(text)")
        }
        return text
    }

    func write(_ path: String, _ contents: String) {
        #expect(FileManager.default.createFile(atPath: root + "/" + path, contents: Data(contents.utf8)))
    }

    /// `repo` with one commit on `main`.
    func makeRepository() throws {
        try home.folder("repo/sub")
        try run(["init", "-q", "-b", "main"])
        write("repo/a.txt", "a\n")
        write("repo/b.txt", "b\n")
        write("repo/with space.txt", "s\n")
        write("repo/sub/keep.txt", "k\n")
        try run(["add", "."])
        try run(["commit", "-q", "-m", "one"])
    }

    func scanner(runner: any CommandRunner = ProcessCommandRunner()) -> GitScanner {
        GitScanner(runner: runner, home: root, git: { GitExecutable.locate() }, now: { Date(timeIntervalSince1970: 0) },
                   timeout: .seconds(GitService.scanTimeoutSeconds))
    }
}

struct GitPorcelainTests {
    @Test func headersParseFromBattysFixtures() {
        let clean = parse(nulJoined("# branch.oid 6d130667d3ab53021e0e180671b4abe6fedbffa5", "# branch.head main"))
        #expect(clean.branch == "main" && !clean.isDetached && clean.oid == "6d130667d3ab53021e0e180671b4abe6fedbffa5")
        #expect(clean.ahead == 0 && clean.behind == 0 && !clean.hasUpstream && clean.stashCount == 0)
        #expect(clean.staged.totalCount == 0 && clean.unstaged.totalCount == 0 && clean.untracked.totalCount == 0)

        let detached = parse(nulJoined("# branch.oid 022b020854b081e9a3380985ae7231628902b0d4", "# branch.head (detached)"))
        #expect(detached.branch == nil && detached.isDetached && detached.oid == "022b020854b081e9a3380985ae7231628902b0d4")

        let initial = parse(nulJoined("# branch.oid (initial)", "# branch.head main", "? f.txt"))
        #expect(initial.oid == "(initial)" && initial.branch == "main" && initial.untracked.plain == list(.init(path: "f.txt", kind: .untracked)))

        let upstream = parse(nulJoined("# branch.oid fb38fc8f7cf1d2ae97957456e88d901dc1c128ee", "# branch.head main2",
                                       "# branch.upstream origin/main2", "# branch.ab +2 -1", "# stash 1"))
        #expect(upstream.hasUpstream && upstream.ahead == 2 && upstream.behind == 1 && upstream.stashCount == 1)

        let empty = parse(Data())
        #expect(empty == GitPorcelainStatus())
    }

    @Test func entriesSplitIntoStagedUnstagedUntrackedAndConflicted() {
        let sha = "ce013625030ba8dba906f756967f9e9ca394464a"
        let both = parse(nulJoined("# branch.head main", "1 MM N... 100644 100644 100644 \(sha) \(sha) a.txt"))
        #expect(both.staged.plain == list(.init(path: "a.txt", kind: .modified)) && both.unstaged.plain == list(.init(path: "a.txt", kind: .modified)))

        let kinds = parse(nulJoined(
            "1 A. N... 000000 100644 100644 \(sha) \(sha) new.txt",
            "1 D. N... 100644 000000 000000 \(sha) \(sha) gone.txt",
            "1 .T N... 100644 120000 120000 \(sha) \(sha) link"))
        #expect(kinds.staged.plain == list(.init(path: "new.txt", kind: .added), .init(path: "gone.txt", kind: .deleted)))
        #expect(kinds.unstaged.plain == list(.init(path: "link", kind: .modified)))

        let mixed = parse(nulJoined(
            "# branch.oid 6d130667d3ab53021e0e180671b4abe6fedbffa5", "# branch.head feature", "# stash 1",
            "1 M. N... 100644 100644 100644 \(sha) \(sha) a.txt",
            "2 R. N... 100644 100644 100644 \(sha) \(sha) R100 c.txt", "b.txt",
            "u UU N... 100644 100644 100644 100644 \(sha) \(sha) \(sha) conflict.txt",
            "? d.txt"))
        #expect(mixed.branch == "feature" && mixed.stashCount == 1)
        #expect(mixed.staged.plain == list(.init(path: "a.txt", kind: .modified), .init(path: "c.txt", origPath: "b.txt", kind: .renamed)))
        #expect(mixed.unstaged.totalCount == 0)
        #expect(mixed.conflicted.plain == list(.init(path: "conflict.txt", kind: .unmerged)))
        #expect(mixed.untracked.plain == list(.init(path: "d.txt", kind: .untracked)))
    }

    @Test func pathsAreRawBytesWithSpacesQuotesNewlinesAndBadUTF8() {
        let sha = "aaaa"
        var output = nulJoined(
            "1 .M N... 100644 100644 100644 \(sha) \(sha) renamed with space.txt",
            "1 .M N... 100644 100644 100644 \(sha) \(sha) café.txt",
            "1 .M N... 100644 100644 100644 \(sha) \(sha) quote\"file.txt",
            "2 RM N... 100644 100644 100644 \(sha) \(sha) R90 new\nline.txt", "1 old.txt",
            "? # not a header",
            "? two\nlines")
        output += Data([0]) + Data("? bad".utf8) + Data([0xFF, 0x2E]) + Data([0])
        let result = parse(output)
        #expect(result.unstaged.entries.map(\.path) == ["renamed with space.txt", "café.txt", "quote\"file.txt", "new\nline.txt"])
        #expect(result.staged.plain == list(.init(path: "new\nline.txt", origPath: "1 old.txt", kind: .renamed)))
        #expect(result.untracked.entries.map(\.path) == ["# not a header", "two\nlines", "bad\u{FFFD}."])
    }

    @Test func malformedRecordsAreSkipped() {
        let result = parse(nulJoined("1 M", "2 R. N...", "u UU", "?", "?x", "zzz", "1 .M N... 1 2 3 a b ok.txt"))
        #expect(result.unstaged.plain == list(.init(path: "ok.txt", kind: .modified)))
        #expect(result.staged.totalCount == 0 && result.conflicted.totalCount == 0 && result.untracked.totalCount == 0)
    }

    @Test func listsAreCappedWithTrueCountsAndAByteBudget() {
        let many = Data((0..<5).map { "? f\($0)\0" }.joined().utf8)
        let capped = parse(many, maxEntries: 3)
        #expect(capped.untracked.entries.map(\.path) == ["f0", "f1", "f2"] && capped.untracked.totalCount == 5)

        // Each "fN" costs 4 bytes of JSON; a control character costs 6.
        let budgeted = parse(many, bytes: 10)
        #expect(budgeted.untracked.entries.map(\.path) == ["f0", "f1"] && budgeted.untracked.totalCount == 5)
        #expect(GitListBudget.jsonCost("a\nb\"") == 2 + 1 + 6 + 1 + 2)

        // Once one doesn't fit, nothing later is added to any list, so each list is a prefix.
        let sha = "aaaa"
        let mixed = parse(nulJoined("? \(String(repeating: "x", count: 40))", "1 .M N... 1 2 3 \(sha) \(sha) y", "? z"), bytes: 30)
        #expect(mixed.untracked.entries.isEmpty && mixed.untracked.totalCount == 2)
        #expect(mixed.unstaged.entries.isEmpty && mixed.unstaged.totalCount == 1)
    }

    @Test func worktreesParseInGitsOrderAndMarkTheCurrentOne() {
        let sha = "6d130667d3ab53021e0e180671b4abe6fedbffa5"
        var budget = GitListBudget()
        let output = nulJoined(
            "worktree /main", "HEAD \(sha)", "branch refs/heads/main", "",
            "worktree /tmp/my worktree/a\nb", "HEAD \(sha)", "branch refs/heads/issue/0488", "futureattr x", "",
            "worktree /wt", "HEAD \(sha)", "detached", "locked on a usb stick", "prunable gitdir file points to non-existent location", "",
            "worktree /bare.git", "bare", "",
            "worktree /locked", "HEAD \(sha)", "detached", "locked", "prunable")
        let worktrees = GitWorktreeParser.parse(output, current: "/tmp/my worktree/a\nb", budget: &budget)
        #expect(worktrees == [
            GitWorktree(path: "/main", headSHA: sha, branch: "main"),
            GitWorktree(path: "/tmp/my worktree/a\nb", headSHA: sha, branch: "issue/0488", isCurrent: true),
            GitWorktree(path: "/wt", headSHA: sha, isDetached: true, isLocked: true, lockReason: "on a usb stick", isPrunable: true,
                        pruneReason: "gitdir file points to non-existent location"),
            GitWorktree(path: "/bare.git", isBare: true),
            GitWorktree(path: "/locked", headSHA: sha, isDetached: true, isLocked: true, isPrunable: true),
        ])
        var none = GitListBudget()
        #expect(GitWorktreeParser.parse(Data(), current: "/x", budget: &none).isEmpty)
        var small = GitListBudget(bytes: 20)
        #expect(GitWorktreeParser.parse(output, current: "/main", maxEntries: 4, budget: &small).map(\.path) == ["/main"])
    }

    @Test func theWatchFilterIgnoresGitInternalsButTheStatusFiles() {
        let filter = GitWatchFilter(gitDirectory: "/r/.git/worktrees/w", commonDirectory: "/r/.git")
        for path in ["/w/a.txt", "/w/.gitignore", "/w/sub/.git", "/r/.git/worktrees/w/index", "/r/.git/worktrees/w/HEAD",
                     "/r/.git/refs/heads/main", "/r/.git/refs", "/r/.git/packed-refs", "/r/.git/HEAD", "/r/.git",
                     "/r/.git/worktrees/w/rebase-merge/done", "/r/.git/worktrees/w/MERGE_HEAD", "/r/.git/worktrees/x/HEAD",
                     "/r/.gitx/objects/aa"] {
            #expect(filter.isRelevant(path), "\(path)")
        }
        // The common folder's index and markers are the main worktree's, as are other worktrees' indexes (#0236).
        for path in ["/r/.git/objects/aa/bb", "/r/.git/index.lock", "/r/.git/logs/HEAD", "/r/.git/FETCH_HEAD",
                     "/r/.git/worktrees/w/index.lock", "/r/.git/worktrees/w/logs/HEAD", "/r/.git/config", "/r/.git/index",
                     "/r/.git/MERGE_HEAD", "/r/.git/CHERRY_PICK_HEAD", "/r/.git/rebase-merge/done", "/r/.git/worktrees/x/index",
                     "/r/.git/worktrees/x/logs/HEAD"] {
            #expect(!filter.isRelevant(path), "\(path)")
        }
        let main = GitWatchFilter(gitDirectory: "/r/.git", commonDirectory: "/r/.git")
        for path in ["/r/.git/index", "/r/.git/MERGE_HEAD", "/r/.git/HEAD", "/r/.git/worktrees/w/HEAD"] {
            #expect(main.isRelevant(path), "\(path)")
        }
        #expect(!main.isRelevant("/r/.git/worktrees/w/index"))
        // A submodule's state under modules/ is the superproject's too (#0250), but not its objects.
        for path in ["/r/.git/modules/m/index", "/r/.git/modules/m/HEAD", "/r/.git/modules/m/refs/heads/main",
                     "/r/.git/modules/a/modules/b/HEAD"] {
            #expect(main.isRelevant(path), "\(path)")
        }
        for path in ["/r/.git/modules/m/objects/aa/bb", "/r/.git/modules/m/index.lock", "/r/.git/modules/m/config",
                     "/r/.git/modules/m/objects/refs"] {
            #expect(!main.isRelevant(path), "\(path)")
        }
    }

    @Test func gitIsTheDeveloperFoldersBinaryNeverTheShim() throws {
        let git = try #require(GitExecutable.locate())
        #expect(git.hasSuffix("/usr/bin/git") && git != "/usr/bin/git" && access(git, X_OK) == 0)
        #expect(GitExecutable.candidates().allSatisfy { $0 != "/usr/bin/git" })
    }

    @Test func updatesEncodeTheGit1Schema() throws {
        let status = GitRepositoryStatus(
            repoName: "r", toplevel: "/r", detachedSHA: "abc", operation: .merge,
            conflicted: list(.init(path: "c", kind: .unmerged)), staged: GitStatusList(entries: [.init(path: "n", origPath: "o", kind: .renamed)], totalCount: 3),
            worktrees: [GitWorktree(path: "/r", isCurrent: true)], scannedAt: Date(timeIntervalSince1970: 0))
        let json = try #require(String(data: try BelfryJSON.encoder().encode(GitStatusUpdate(state: .snapshot, status: status)), encoding: .utf8))
        for fragment in [#""state":"snapshot""#, #""repoName":"r""#, #""detachedSHA":"abc""#, #""operation":"merge""#,
                         #""kind":"unmerged""#, #""origPath":"o""#, #""totalCount":3"#, #""isCurrent":true"#, #""scannedAt":"1970-01-01T00:00:00Z""#,
                         #""stashCount":0"#, #""hasUpstream":false"#, #""isWorktree":false"#] {
            #expect(json.contains(fragment), "\(fragment)")
        }
        #expect(!json.contains("branch\""))
        let failed = try BelfryJSON.encoder().encode(GitStatusUpdate.scanFailed(.needsPermissionOnServer, "m"))
        #expect(String(decoding: failed, as: UTF8.self).contains(#""failure":{"code":"needsPermissionOnServer","message":"m"}"#))
        let future = try BelfryJSON.decoder().decode(GitStatusUpdate.self, from: Data(#"{"state":"later","failure":{"code":"newCode"}}"#.utf8))
        #expect(future.state.rawValue == "later" && future.failure?.code.rawValue == "newCode")
    }
}

/// A runner that answers from a script and records each command.
final class ScriptedRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [CommandSpec] = []
    private let answer: @Sendable (CommandSpec) -> Result<CommandResult, CommandError>

    init(_ answer: @escaping @Sendable (CommandSpec) -> Result<CommandResult, CommandError>) {
        self.answer = answer
    }

    var commands: [CommandSpec] { lock.withLock { recorded } }

    func run(_ command: CommandSpec) async throws(CommandError) -> CommandResult {
        lock.withLock { recorded.append(command) }
        return try answer(command).get()
    }

    func stream(_ command: CommandSpec, onLine: @escaping @Sendable (CommandOutputLine) -> Void) async throws(CommandError) -> CommandResult {
        try await run(command)
    }

    func stop() async {}
}

@Suite(.timeLimit(.minutes(1))) struct GitScannerTests {
    @Test func aRealRepositoryScansThroughTheRunner() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        fixture.write("repo/a.txt", "a2\n")
        try fixture.run(["add", "a.txt"])
        fixture.write("repo/with space.txt", "s2\n")
        try fixture.run(["mv", "b.txt", "c d.txt"])
        fixture.write("repo/new\nline.txt", "n\n")
        fixture.write("repo/sub/untracked file.txt", "u\n")
        let scanner = fixture.scanner()
        let toplevel = fixture.real + "/repo"
        #expect(await scanner.resolve(fixture.root + "/repo/sub") == .toplevel(toplevel))
        #expect(await scanner.resolve(fixture.root) == .update(.notARepository))
        #expect(await scanner.resolve(fixture.root + "/missing") == .update(.notARepository))
        #expect(await scanner.resolve(fixture.root + "/repo/.git") == .update(.notARepository))

        let scan = try #require(await scanner.scan(toplevel))
        let status = try #require(scan.update.status)
        #expect(scan.update.state == .snapshot)
        #expect(scan.filter == GitWatchFilter(gitDirectory: toplevel + "/.git", commonDirectory: toplevel + "/.git"))
        #expect(status.repoName == "repo" && status.toplevel == toplevel && status.branch == "main" && status.detachedSHA == nil)
        #expect(status.operation == .none && !status.isWorktree && status.submoduleParentName == nil && !status.hasUpstream)
        #expect(status.staged.plain == list(.init(path: "a.txt", kind: .modified), .init(path: "c d.txt", origPath: "b.txt", kind: .renamed)))
        #expect(status.unstaged.plain == list(.init(path: "with space.txt", kind: .modified)))
        #expect(status.untracked.plain == list(.init(path: "new\nline.txt", kind: .untracked), .init(path: "sub/untracked file.txt", kind: .untracked)))
        #expect(status.worktrees == [GitWorktree(path: toplevel, headSHA: status.worktrees.first?.headSHA, branch: "main", isCurrent: true)])
        #expect(status.scannedAt == Date(timeIntervalSince1970: 0))

        // The scan took no lock and left the index alone.
        #expect(!FileManager.default.fileExists(atPath: toplevel + "/.git/index.lock"))
    }

    @Test func aMergeConflictALinkedWorktreeAndADetachedHead() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        try fixture.run(["worktree", "add", "-q", "--detach", fixture.root + "/linked", "HEAD"])
        try fixture.run(["checkout", "-q", "-b", "other"])
        fixture.write("repo/a.txt", "other\n")
        try fixture.run(["commit", "-q", "-am", "other"])
        try fixture.run(["checkout", "-q", "main"])
        fixture.write("repo/a.txt", "main\n")
        try fixture.run(["commit", "-q", "-am", "main"])
        try fixture.run(["merge", "-q", "other"], allowFailure: true)

        let scanner = fixture.scanner()
        let toplevel = fixture.real + "/repo"
        let status = try #require(await scanner.scan(toplevel)?.update.status)
        #expect(status.operation == .merge)
        #expect(status.conflicted.plain == list(.init(path: "a.txt", kind: .unmerged)))
        #expect(status.worktrees.count == 2 && status.worktrees.first?.path == toplevel)
        #expect(status.worktrees.map(\.isCurrent) == [true, false])

        let linked = try #require(await scanner.scan(fixture.real + "/linked"))
        let linkedStatus = try #require(linked.update.status)
        #expect(linkedStatus.isWorktree && linkedStatus.branch == nil && linkedStatus.detachedSHA?.count == 40)
        #expect(linkedStatus.worktrees.map(\.isCurrent) == [false, true])
        #expect(linked.filter == GitWatchFilter(gitDirectory: toplevel + "/.git/worktrees/linked", commonDirectory: toplevel + "/.git"))
    }

    @Test func everyCallIsHardenedArgvWithAnExplicitEnvironment() async throws {
        let runner = ScriptedRunner { command in
            if command.arguments.contains("--git-dir") {
                return .success(CommandResult(outcome: .exited(0), stdout: Data("/r/.git\n/r/.git\n".utf8)))
            }
            return .success(CommandResult(outcome: .exited(0)))
        }
        let scanner = GitScanner(runner: runner, home: "/Users/u", git: { "/opt/dev/usr/bin/git" }, now: { Date() }, timeout: .seconds(10))
        _ = await scanner.resolve("/r/sub")
        _ = await scanner.scan("/r")
        let commands = runner.commands
        #expect(commands.map { Array($0.arguments.dropFirst(5)) } == [
            ["rev-parse", "--show-toplevel"],
            ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"],
            ["rev-parse", "--show-superproject-working-tree"],
            ["status", "--porcelain=v2", "--branch", "--show-stash", "-z"],
            ["worktree", "list", "--porcelain", "-z"],
        ])
        #expect(commands.map(\.workingDirectory) == ["/r/sub", "/r", "/r", "/r", "/r"])
        for command in commands {
            #expect(command.executable == "/opt/dev/usr/bin/git")
            #expect(Array(command.arguments.prefix(5)) == ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"])
            #expect(command.environment == ["HOME": "/Users/u", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
                                            "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_PAGER": "cat", "PAGER": "cat"])
            #expect(command.timeout.map { $0 > .zero && $0 <= .seconds(10) } == true)
        }
        #expect(commands[3].stdoutLimit == GitService.maxPorcelainBytes)
    }

    @Test func failuresBecomeScanFailedCodes() async throws {
        func outcome(_ result: Result<CommandResult, CommandError>, path: String = "/r", git: String? = "/g/usr/bin/git") async -> GitScanner.Resolution? {
            let scanner = GitScanner(runner: ScriptedRunner { _ in result }, home: "/Users/u", git: { git }, now: { Date() }, timeout: .seconds(10))
            return await scanner.resolve(path)
        }
        func failed(_ code: GitScanFailureCode) -> (GitScanner.Resolution?) -> Bool {
            { if case .update(let update) = $0 { update.state == .scanFailed && update.failure?.code == code } else { false } }
        }
        #expect(failed(.gitUnavailable)(await outcome(.success(CommandResult(outcome: .exited(0))), git: nil)))
        #expect(failed(.timedOut)(await outcome(.success(CommandResult(outcome: .timedOut)))))
        #expect(failed(.needsPermissionOnServer)(await outcome(.success(CommandResult(outcome: .timedOut)), path: "/Users/u/Documents/r")))
        #expect(failed(.needsPermissionOnServer)(await outcome(.success(CommandResult(outcome: .timedOut)), path: "/Volumes/Disk/r")))
        #expect(failed(.needsPermissionOnServer)(await outcome(.failure(.spawnFailed(EPERM)), path: "/Users/u/Desktop/r")))
        #expect(failed(.needsPermissionOnServer)(await outcome(.success(CommandResult(
            outcome: .exited(128), stderr: Data("fatal: cannot open: Operation not permitted\n".utf8))), path: "/Users/u/Downloads")))
        #expect(failed(.failed)(await outcome(.failure(.spawnFailed(EACCES)))))
        #expect(failed(.outputTooLarge)(await outcome(.success(CommandResult(outcome: .outputCapped, stdoutTruncated: true)))))
        #expect(await outcome(.failure(.spawnFailed(ENOENT))) == .update(.notARepository))
        #expect(await outcome(.success(CommandResult(outcome: .exited(128), stderr: Data(
            "fatal: not a git repository (or any of the parent directories): .git\n".utf8)))) == .update(.notARepository))
        let dubious = await outcome(.success(CommandResult(outcome: .exited(128), stderr: Data(
            "fatal: detected dubious ownership in repository at '/r'\nTo add an exception...\n".utf8))))
        #expect(dubious == .update(.scanFailed(.failed, "fatal: detected dubious ownership in repository at '/r'")))
        #expect(await outcome(.success(CommandResult(outcome: .interrupted))) == nil)
        #expect(await outcome(.failure(.interrupted)) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct GitSchedulingTests {
    @Test func scansAreDebouncedAndSpacedByTheirDuration() async throws {
        let clock = ManualDataClock()
        let (events, sink) = AsyncStream<String>.makeStream()
        let workTime = LockedValue<Duration>(.zero)
        let schedule = ScanSchedule(clock: clock, gate: ScanGate(limit: 4), debounce: .milliseconds(400), minimumSpacing: .seconds(1),
                                    maximumWait: .seconds(2))
        let scheduler = ScanScheduler(schedule: schedule) { _ in
            sink.yield("start \(clock.now)")
            let took = workTime.withLock { $0 }
            if took > .zero { clock.advance(by: took) }
            sink.yield("end")
        }
        var log = events.makeAsyncIterator()
        await scheduler.start()
        #expect(await log.next() == "start \(Duration.zero)")
        #expect(await log.next() == "end")

        // A change waits out the debounce, then the 1 s minimum spacing since the last start.
        await scheduler.changed()
        #expect(await clock.sleepers() == [.seconds(1)])
        clock.advance(by: .milliseconds(999))
        #expect(await clock.sleepers(where: { $0 == [.seconds(1)] }) == [.seconds(1)])
        workTime.withLock { $0 = .seconds(3) }
        clock.advance(by: .milliseconds(1))
        #expect(await log.next() == "start \(Duration.seconds(1))")
        #expect(await log.next() == "end")

        // That run took 3 s, so the next starts no sooner than 6 s after it started, and changes
        // made meanwhile make one run.
        await scheduler.changed()
        await scheduler.changed()
        #expect(await clock.sleepers(where: { $0 == [.seconds(7)] }) == [.seconds(7)])
        workTime.withLock { $0 = .zero }

        // A change just before then doesn't push the run: the burst began 2 s (its maximum wait) ago.
        clock.advance(by: .milliseconds(2900))
        await scheduler.changed()
        clock.advance(by: .milliseconds(100))
        #expect(await log.next() == "start \(Duration.seconds(7))")
        #expect(await log.next() == "end")

        // A burst that began at the run is held to the spacing, and a change near its end pushes
        // it by the 400 ms debounce.
        await scheduler.changed()
        #expect(await clock.sleepers(where: { $0 == [.seconds(8)] }) == [.seconds(8)])
        clock.advance(by: .milliseconds(900))
        await scheduler.changed()
        clock.advance(by: .milliseconds(100))
        #expect(await clock.sleepers(where: { $0 == [.milliseconds(8300)] }) == [.milliseconds(8300)])
        clock.advance(by: .milliseconds(300))
        #expect(await log.next() == "start \(Duration.milliseconds(8300))")
        #expect(await log.next() == "end")
        await scheduler.stop()
        #expect(await clock.sleepers(where: { $0.isEmpty }).isEmpty)
    }

    /// Changes every 100 ms for 10 s: each burst is scanned 1 s after its first change (#0234).
    @Test func changesThatNeverGoQuietAreScannedAtTheMaximumWait() async throws {
        let clock = ManualDataClock()
        let (events, sink) = AsyncStream<Duration>.makeStream()
        let schedule = ScanSchedule(clock: clock, gate: ScanGate(limit: 4), debounce: .milliseconds(400),
                                    minimumSpacing: .seconds(1), maximumWait: .seconds(1))
        let scheduler = ScanScheduler(schedule: schedule) { _ in sink.yield(clock.now) }
        var log = events.makeAsyncIterator()
        await scheduler.start()
        #expect(await log.next() == .zero)
        var scans: [Duration] = []
        for step in 1...100 {
            if step > 1 { _ = await clock.sleepers() }
            clock.advance(by: .milliseconds(100))
            if step > 1, step % 10 == 1, let scan = await log.next() { scans.append(scan) }
            await scheduler.changed()
        }
        #expect(scans == (1...9).map { .milliseconds($0 * 1000 + 100) })
        _ = await clock.sleepers()
        await scheduler.stop()
        sink.finish()
        #expect(await log.next() == nil)
    }

    @Test func theGateRunsAtMostItsLimitInOrderAndSkipsCancelledWaiters() async throws {
        let gate = ScanGate(limit: 2)
        #expect(await gate.acquire())
        #expect(await gate.acquire())
        let (order, recorder) = AsyncStream<Int>.makeStream()
        let third = Task { if await gate.acquire() { recorder.yield(3) } }
        while gate.waiting < 1 { await Task.yield() }
        let cancelled = Task { await gate.acquire() }
        while gate.waiting < 2 { await Task.yield() }
        let fifth = Task { if await gate.acquire() { recorder.yield(5) } }
        while gate.waiting < 3 { await Task.yield() }
        cancelled.cancel()
        #expect(await cancelled.value == false)
        var received = order.makeAsyncIterator()
        gate.release()
        #expect(await received.next() == 3)
        gate.release()
        #expect(await received.next() == 5)
        _ = await (third.value, fifth.value)
        #expect(gate.started == 4)
    }

    @Test func theFSEventsWatcherReportsChangedFiles() async throws {
        let home = try TemporaryHome()
        try home.folder("watched/deep")
        let (changes, continuation) = AsyncStream<[String]>.makeStream()
        let watcher = try #require(FolderWatchers.system([home.real + "/watched"]) { continuation.yield($0) })
        #expect(FileManager.default.createFile(atPath: home.root + "/watched/deep/file.txt", contents: Data("x".utf8)))
        var iterator = changes.makeAsyncIterator()
        var seen: [String] = []
        while !seen.contains(home.real + "/watched/deep/file.txt") {
            seen += try #require(await iterator.next())
        }
        watcher.stop()
    }
}

/// Watchers a test fires by hand.
final class ManualWatchers: @unchecked Sendable {
    private let lock = NSLock()
    private var watchers: [(id: UUID, paths: [String], onChange: @Sendable ([String]) -> Void)] = []
    private var waiters: [(paths: [String], continuation: CheckedContinuation<Void, Never>)] = []

    final class Watcher: FolderWatcher, @unchecked Sendable {
        let stopHandler: @Sendable () -> Void
        init(stop: @escaping @Sendable () -> Void) { stopHandler = stop }
        func stop() { stopHandler() }
    }

    var factory: FolderWatcherFactory {
        { [self] paths, onChange in
            let id = UUID()
            let ready = lock.withLock {
                watchers.append((id, paths, onChange))
                let ready = waiters.filter { $0.paths == paths }
                waiters.removeAll { $0.paths == paths }
                return ready
            }
            for waiter in ready { waiter.continuation.resume() }
            return Watcher { [self] in lock.withLock { watchers.removeAll { $0.id == id } } }
        }
    }

    var watched: [[String]] { lock.withLock { watchers.map(\.paths) } }

    func waitForWatcher(_ paths: [String]) async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if watchers.contains(where: { $0.paths == paths }) { return true }
                waiters.append((paths, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func fire(_ changed: [String]) {
        let callbacks = lock.withLock { watchers.map(\.onChange) }
        for callback in callbacks { callback(changed) }
    }

    /// Like FSEvents: each watcher hears only the changes inside the folders it watches.
    func fireRouted(_ changed: [String]) {
        let deliveries = lock.withLock {
            watchers.map { watcher in
                (watcher.onChange, changed.filter { path in watcher.paths.contains { path == $0 || path.hasPrefix($0 + "/") } })
            }
        }
        for (callback, paths) in deliveries where !paths.isEmpty { callback(paths) }
    }
}

/// `git/1` end to end: `BelfryClient` subscribes to a real server over pinned mutual TLS; git runs
/// for real through `ProcessCommandRunner` on a temporary repository; watchers and both clocks are
/// moved by hand.
@Suite(.timeLimit(.minutes(1))) struct GitServiceEndToEndTests {
    let hubClock = ManualDataClock()
    let scanClock = ManualDataClock()
    let watchers = ManualWatchers()

    func makeService(_ fixture: GitFixture) -> GitDataService {
        GitDataService(runner: ProcessCommandRunner(), home: fixture.root, clock: scanClock, watchers: watchers.factory,
                       git: { GitExecutable.locate() }, now: { Date() })
    }

    func subscribe(_ connection: BelfryDataConnection, _ path: String) async throws -> BelfryDataSubscription<GitStatusUpdate> {
        try await connection.subscribe(service: DataServiceName.git, version: GitService.version, topic: GitService.statusTopic,
                                       params: GitStatusParams(path: path), as: GitStatusUpdate.self)
    }

    /// The next update that isn't `loading`, letting the hub send it (one snapshot a second).
    func settled(_ updates: inout BelfryDataSubscription<GitStatusUpdate>.AsyncIterator) async throws -> GitStatusUpdate {
        var update = try #require(try await updates.next()).value
        while update.state == .loading {
            _ = await hubClock.sleepers()
            hubClock.advance(by: .seconds(1))
            update = try #require(try await updates.next()).value
        }
        return update
    }

    /// Lets the scheduler past its debounce and spacing, then the hub send the result.
    func rescan(_ updates: inout BelfryDataSubscription<GitStatusUpdate>.AsyncIterator) async throws -> GitStatusUpdate {
        let due = try #require(await scanClock.sleepers().max())
        scanClock.advance(by: due - scanClock.now)
        _ = await hubClock.sleepers()
        hubClock.advance(by: .seconds(1))
        return try #require(try await updates.next()).value
    }

    @Test func aPairedDeviceFollowsARepositoryAsItChanges() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        let toplevel = fixture.real + "/repo"
        let service = makeService(fixture)
        let hub = DataHub(services: [service], clock: hubClock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            #expect(try await client.info().capabilities == [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, "git/1", ServerCapability.gitRescan])
            let connection = try await client.dataConnection()
            #expect(connection.hello.capabilities == ["git/1"])

            let sub = try await subscribe(connection, "~/repo/sub")
            #expect(sub.opened.service == "git")
            var subUpdates = sub.makeAsyncIterator()
            let first = try await settled(&subUpdates)
            let status = try #require(first.status)
            #expect(first.state == .snapshot && status.toplevel == toplevel && status.branch == "main")
            #expect(status.unstaged.totalCount == 0 && status.untracked.totalCount == 0)
            await watchers.waitForWatcher([toplevel])

            // Another path in the same repository shares its monitor and gets the newest status.
            let root = try await subscribe(connection, fixture.root + "/repo")
            var rootUpdates = root.makeAsyncIterator()
            #expect(try await settled(&rootUpdates).status?.toplevel == toplevel)
            #expect(await service.repositoryCount == 1)
            #expect(await hub.producerCount == 2)
            let scans = service.scansStarted

            // A change in the working tree is scanned once and sent to both.
            fixture.write("repo/a.txt", "changed\n")
            fixture.write("repo/fresh.txt", "new\n")
            watchers.fire([toplevel + "/a.txt", toplevel + "/fresh.txt"])
            let changed = try await rescan(&subUpdates)
            #expect(changed.status?.unstaged.plain == list(.init(path: "a.txt", kind: .modified)))
            #expect(changed.status?.untracked.plain == list(.init(path: "fresh.txt", kind: .untracked)))
            _ = await hubClock.sleepers(where: { $0.isEmpty })
            #expect(try await rootUpdates.next()?.value.status?.unstaged.totalCount == 1)
            #expect(service.scansStarted == scans + 1)

            // Staging changes only the index, which the watcher reports from inside .git.
            try fixture.run(["add", "a.txt"])
            watchers.fire([toplevel + "/.git/objects/aa/bb", toplevel + "/.git/index"])
            let staged = try await rescan(&subUpdates)
            #expect(staged.status?.staged.plain == list(.init(path: "a.txt", kind: .modified)))
            #expect(staged.status?.unstaged.totalCount == 0)

            // The last subscriber leaving stops the monitor and its watcher.
            await sub.close()
            await root.close()
            while await service.repositoryCount > 0 { await Task.yield() }
            #expect(watchers.watched.isEmpty)
            connection.close()
        }
    }

    @Test func aFolderOutsideARepositoryIsFollowedUntilItBecomesOne() async throws {
        let fixture = try GitFixture()
        try fixture.home.folder("plain")
        let service = makeService(fixture)
        let hub = DataHub(services: [service], clock: hubClock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "~/plain")
            var updates = subscription.makeAsyncIterator()
            #expect(try await settled(&updates) == .notARepository)
            await watchers.waitForWatcher([fixture.root + "/plain"])

            try fixture.run(["init", "-q", "-b", "trunk"], in: "plain")
            watchers.fire([fixture.real + "/plain/.git"])
            let due = try #require(await scanClock.sleepers().max())
            scanClock.advance(by: due - scanClock.now)
            _ = await hubClock.sleepers()
            hubClock.advance(by: .seconds(1))
            let found = try #require(try await updates.next()).value
            #expect(found.state == .snapshot && found.status?.branch == "trunk" && found.status?.toplevel == fixture.real + "/plain")

            // Resuming sends the newest status again.
            await subscription.pause()
            await subscription.resume()
            _ = await hubClock.sleepers()
            hubClock.advance(by: .seconds(1))
            #expect(try await updates.next()?.value == found)

            // A hand-off stops every repository's watcher and scans.
            #expect(await service.repositoryCount == 1)
            await service.stop()
            #expect(await service.repositoryCount == 0)
            #expect(watchers.watched.isEmpty)
            connection.close()
        }
    }

    @Test func observersAreNotOfferedGitAndBadParamsAreRefused() async throws {
        let fixture = try GitFixture()
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: DataHub(services: [makeService(fixture)], clock: hubClock)) { server in
            let connection = try await server.client(book).dataConnection()
            func refusal(_ topic: String, _ params: JSONValue?) async -> DataErrorCode? {
                do {
                    _ = try await connection.subscribe(DataOpen(service: DataServiceName.git, version: 1, topic: topic, params: params))
                } catch let BelfryDataError.refused(error) {
                    return error.code
                } catch {
                    return .other("\(error)")
                }
                return nil
            }
            #expect(await refusal("diff", .object(["path": .string("/tmp")])) == .unknownRequest)
            #expect(await refusal("status", nil) == .badParams)
            #expect(await refusal("status", .object(["path": .int(1)])) == .badParams)
            #expect(await refusal("status", .object(["path": .string("relative")])) == .badParams)
            #expect(await refusal("status", .object(["path": .string("~other/x")])) == .badParams)
            #expect(await refusal("status", .object(["path": .string("/a\0b")])) == .badParams)
            #expect(await refusal("status", .object(["path": .string("/" + String(repeating: "a", count: 5000))])) == .badParams)
            connection.close()
        }
        let watcher = try DeviceIdentity.ephemeral(name: "watcher")
        try await LoopbackServer.with(pairedClients: [watcher], permissions: [.observeOthers],
                                      dataHub: DataHub(services: [makeService(fixture)], clock: hubClock)) { server in
            let connection = try await server.client(watcher).dataConnection()
            #expect(connection.hello.capabilities.isEmpty)
            do {
                _ = try await subscribe(connection, "/tmp")
                Issue.record("an observer opened git/1")
            } catch let BelfryDataError.refused(error) {
                #expect(error.code == .notPermitted)
            }
            connection.close()
        }
    }
}

/// `git/1` on protected locations: no git and no watcher unless the subscription sets `touch`.
/// The home is a made-up `/Users/cam` and git only ever reaches a recording runner, so nothing
/// here looks a protected folder up.
@Suite(.timeLimit(.minutes(1))) struct GitProtectedPathTests {
    let hubClock = ManualDataClock()
    let scanClock = ManualDataClock()
    let watchers = ManualWatchers()

    func makeService(_ runner: ScriptedRunner) -> GitDataService {
        GitDataService(runner: runner, home: "/Users/cam", clock: scanClock, watchers: watchers.factory,
                       git: { "/g/usr/bin/git" }, now: { Date() })
    }

    func failure(_ body: () async throws -> Void) async -> DataErrorCode? {
        do {
            try await body()
        } catch let BelfryDataError.requestFailed(error) {
            return error.code
        } catch {
            return .other("\(error)")
        }
        return nil
    }

    @Test func aProtectedPathReportsNeedsPermissionWithoutSpawningGit() async throws {
        let runner = ScriptedRunner { _ in .failure(.spawnFailed(EPERM)) }
        let service = makeService(runner)
        let hub = DataHub(services: [service], clock: hubClock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let untouched = GitStatusUpdate(state: .scanFailed, failure: GitScanFailure(code: .needsPermissionOnServer,
                                                                                        message: GitDataService.untouchedMessage,
                                                                                        accessUnknown: true))
            for path in ["~/Desktop/repo", "/Users/cam/Desktop", "~/Documents/../Documents/x", "~/Desktop/../proj", "/Volumes/Disk/repo"] {
                let subscription = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                                  topic: GitService.statusTopic, params: GitStatusParams(path: path),
                                                                  as: GitStatusUpdate.self)
                var updates = subscription.makeAsyncIterator()
                #expect(try await updates.next()?.value == untouched)
                #expect(await failure {
                    _ = try await subscription.request(GitService.Request.diff, params: GitDiffParams(file: "a.txt"), as: GitDiff.self)
                } == .needsPermissionOnServer)
                #expect(await failure {
                    _ = try await subscription.request(DataRequest(name: GitService.Request.rescan))
                } == .needsPermissionOnServer)
                await subscription.close()
            }
            #expect(runner.commands.isEmpty)
            #expect(watchers.watched.isEmpty)
            #expect(await service.repositoryCount == 0)

            // Opting in runs git there, which is what may raise the prompt.
            let touched = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                         topic: GitService.statusTopic,
                                                         params: GitStatusParams(path: "~/Desktop/repo", touch: true), as: GitStatusUpdate.self)
            var updates = touched.makeAsyncIterator()
            var update = try #require(try await updates.next()).value
            while update.state == .loading {
                _ = await hubClock.sleepers()
                hubClock.advance(by: .seconds(1))
                update = try #require(try await updates.next()).value
            }
            #expect(update == .scanFailed(.needsPermissionOnServer, GitScanner.permissionMessage))
            #expect(update.failure?.accessUnknown == nil)
            let lookup = try #require(runner.commands.first)
            #expect(lookup.arguments.suffix(2) == ["rev-parse", "--show-toplevel"] && lookup.workingDirectory == "/Users/cam/Desktop/repo")
            let before = runner.commands.count
            #expect(await failure {
                _ = try await touched.request(GitService.Request.diff, params: GitDiffParams(file: "a.txt"), as: GitDiff.self)
            } == .timedOut)
            #expect(runner.commands.count == before + 1)
            await touched.close()
            await service.stop()
            connection.close()
        }
    }

    @Test func aSymlinkedPathIntoAProtectedFolderSpawnsNoGit() async throws {
        let runner = ScriptedRunner { _ in .failure(.spawnFailed(EPERM)) }
        let lookup = RecordingLookup.fake(["/Users/cam/proj/repo": .symlink(target: "../Documents/repo"),
                                           "/Users/cam/proj/a": .symlink(target: "b"),
                                           "/Users/cam/proj/b": .symlink(target: "/Users/cam/Desktop"),
                                           "/Users/cam/proj/safe": .symlink(target: "/Users/cam/Developer/repo")])
        let service = GitDataService(runner: runner, home: "/Users/cam", clock: scanClock, watchers: watchers.factory,
                                     git: { "/g/usr/bin/git" }, now: { Date() }, lookup: lookup.fileSystem)
        let hub = DataHub(services: [service], clock: hubClock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let untouched = GitStatusUpdate(state: .scanFailed, failure: GitScanFailure(code: .needsPermissionOnServer,
                                                                                        message: GitDataService.untouchedMessage,
                                                                                        accessUnknown: true))
            for path in ["~/proj/repo", "~/proj/repo/sub", "~/proj/a/repo"] {
                let subscription = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                                  topic: GitService.statusTopic, params: GitStatusParams(path: path),
                                                                  as: GitStatusUpdate.self)
                var updates = subscription.makeAsyncIterator()
                #expect(try await updates.next()?.value == untouched)
                #expect(await failure {
                    _ = try await subscription.request(GitService.Request.diff, params: GitDiffParams(file: "a.txt"), as: GitDiff.self)
                } == .needsPermissionOnServer)
                await subscription.close()
            }
            #expect(runner.commands.isEmpty)
            #expect(watchers.watched.isEmpty)
            #expect(lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: ["/Users/cam"]) })

            // A link that stays outside protected folders is followed as before.
            let safe = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                      topic: GitService.statusTopic, params: GitStatusParams(path: "~/proj/safe"),
                                                      as: GitStatusUpdate.self)
            var updates = safe.makeAsyncIterator()
            #expect(try await updates.next()?.value == .loading)
            await safe.close()
            await service.stop()
            connection.close()
        }
    }

    @Test func anyCaseOfAProtectedPathSpawnsNoGit() async throws {
        let runner = ScriptedRunner { _ in .failure(.spawnFailed(EPERM)) }
        let lookup = RecordingLookup.fake(["/Users/cam/proj/repo": .symlink(target: "../DOCUMENTS/repo")])
        let service = GitDataService(runner: runner, home: "/Users/cam", clock: scanClock, watchers: watchers.factory,
                                     git: { "/g/usr/bin/git" }, now: { Date() }, lookup: lookup.fileSystem)
        let hub = DataHub(services: [service], clock: hubClock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let untouched = GitStatusUpdate(state: .scanFailed, failure: GitScanFailure(code: .needsPermissionOnServer,
                                                                                        message: GitDataService.untouchedMessage,
                                                                                        accessUnknown: true))
            for path in ["~/documents/repo", "~/DESKTOP", "/users/CAM/Downloads/repo", "~/library/Mobile Documents/x",
                         "/System/Volumes/Data/USERS/cam/Documents/repo", "/VOLUMES/Backup/repo", "~/proj/repo"] {
                let subscription = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                                  topic: GitService.statusTopic, params: GitStatusParams(path: path),
                                                                  as: GitStatusUpdate.self)
                var updates = subscription.makeAsyncIterator()
                #expect(try await updates.next()?.value == untouched, "\(path)")
                #expect(await failure {
                    _ = try await subscription.request(GitService.Request.diff, params: GitDiffParams(file: "a.txt"), as: GitDiff.self)
                } == .needsPermissionOnServer)
                await subscription.close()
            }
            #expect(runner.commands.isEmpty)
            #expect(watchers.watched.isEmpty)
            #expect(lookup.paths.allSatisfy { !ProtectedLocations.mayPrompt($0, homes: ["/Users/cam"]) })

            // A look-alike is not protected and loads as before.
            let near = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                      topic: GitService.statusTopic, params: GitStatusParams(path: "~/Documentsx/repo"),
                                                      as: GitStatusUpdate.self)
            var updates = near.makeAsyncIterator()
            #expect(try await updates.next()?.value == .loading)
            await near.close()
            await service.stop()
            connection.close()
        }
    }

    @Test func protectedParamsStayOptionalOnTheWire() throws {
        let params = try BelfryJSON.decoder().decode(GitStatusParams.self, from: Data(#"{"path":"~/x"}"#.utf8))
        #expect(params.touch == nil)
        let failure = GitScanFailure(code: .needsPermissionOnServer, message: "m", accessUnknown: true)
        let json = try #require(String(data: try BelfryJSON.encoder().encode(failure), encoding: .utf8))
        #expect(json.contains(#""accessUnknown":true"#))
        #expect(!(try #require(String(data: try BelfryJSON.encoder().encode(GitScanFailure(code: .failed)), encoding: .utf8))).contains("accessUnknown"))
        let old = try BelfryJSON.decoder().decode(GitScanFailure.self, from: Data(#"{"code":"needsPermissionOnServer"}"#.utf8))
        #expect(old.accessUnknown == nil && old.code == .needsPermissionOnServer)
    }
}
#endif
