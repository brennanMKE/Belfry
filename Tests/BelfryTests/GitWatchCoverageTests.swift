// GitWatchCoverageTests.swift

#if os(macOS)
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
import Foundation
import Testing

/// What a git command writes, as FSEvents reports it: a real watcher on the whole fixture, with a
/// marker file written after the command as the barrier (FSEvents keeps order). The paths are
/// then fired by hand into the monitor's watchers.
final class GitWrites {
    private let root: String
    private let watcher: any FolderWatcher
    private var events: AsyncStream<[String]>.AsyncIterator
    private var markers = 0

    init(_ root: String) async throws {
        self.root = root
        let (stream, continuation) = AsyncStream<[String]>.makeStream()
        watcher = try #require(FolderWatchers.system([root]) { continuation.yield($0) })
        events = stream.makeAsyncIterator()
        _ = try await during {}
    }

    deinit {
        watcher.stop()
    }

    func during(_ body: () throws -> Void) async throws -> [String] {
        try body()
        markers += 1
        let marker = root + "/marker-\(markers)"
        #expect(FileManager.default.createFile(atPath: marker, contents: Data()))
        var seen: [String] = []
        while !seen.contains(marker) { seen += try #require(await events.next()) }
        return Array(Set(seen.filter { !($0 as NSString).lastPathComponent.hasPrefix("marker-") })).sorted()
    }
}

/// One `GitRepositoryMonitor` on a real repository, its watchers and clock moved by hand.
final class GitMonitorHarness {
    let fixture: GitFixture
    let watchers = ManualWatchers()
    let clock = ManualDataClock()
    let repositories: GitRepositories
    let toplevel: String
    private var updates: AsyncStream<Data>.AsyncIterator
    private(set) var filter: GitWatchFilter?

    init(_ fixture: GitFixture, toplevel: String) async {
        self.fixture = fixture
        self.toplevel = toplevel
        let schedule = ScanSchedule(clock: clock, gate: ScanGate(limit: 4), debounce: .milliseconds(400), minimumSpacing: .seconds(1))
        repositories = GitRepositories(scanner: fixture.scanner(), watchers: watchers.factory, schedule: schedule)
        updates = await repositories.follow(toplevel).makeAsyncIterator()
    }

    /// The first snapshot, once the git folders outside the toplevel are watched too.
    func start() async throws -> GitRepositoryStatus {
        let status = try await next()
        filter = await fixture.scanner().scan(toplevel)?.filter
        let found = try #require(filter)
        let folders = Set([found.gitDirectory, found.commonDirectory])
        let outside = folders.filter { folder in
            folder != toplevel && !folder.hasPrefix(toplevel + "/") && !folders.contains { folder.hasPrefix($0 + "/") }
        }.sorted()
        await watchers.waitForWatcher([toplevel])
        if !outside.isEmpty { await watchers.waitForWatcher(outside) }
        return status
    }

    /// Whether these changes reach a watcher of the monitor and pass its filter.
    func triggers(_ changed: [String]) -> Bool {
        let roots = watchers.watched.flatMap { $0 }
        return changed.contains { path in
            roots.contains { path == $0 || path.hasPrefix($0 + "/") } && (filter?.isRelevant(path) ?? true)
        }
    }

    /// Fires the changes, lets the scheduler run, and answers the new snapshot.
    func scanAfter(_ changed: [String]) async throws -> GitRepositoryStatus {
        watchers.fireRouted(changed)
        let due = try #require(await clock.sleepers().max())
        clock.advance(by: due - clock.now)
        return try await next()
    }

    private func next() async throws -> GitRepositoryStatus {
        let data = try #require(await updates.next())
        return try #require(try BelfryJSON.decoder().decode(GitStatusUpdate.self, from: data).status)
    }

    func stop() async {
        await repositories.stopAll()
    }
}

/// #0236: `git add`, commit and checkout in a linked worktree or a submodule write only into git
/// folders outside its toplevel; each must still cause a scan. Another worktree's work must not.
@Suite(.timeLimit(.minutes(1))) struct GitWatchCoverageTests {
    func expectAddCommitCheckout(_ harness: GitMonitorHarness, in folder: String) async throws {
        let fixture = harness.fixture
        let writes = try await GitWrites(fixture.real)
        fixture.write(folder + "/a.txt", "changed\n")
        _ = try await writes.during {}

        let added = try await writes.during { try fixture.run(["add", "a.txt"], in: folder) }
        #expect(harness.triggers(added), "git add wrote \(added)")
        #expect(try await harness.scanAfter(added).staged.entries.map(\.path) == ["a.txt"])

        let committed = try await writes.during { try fixture.run(["commit", "-q", "-m", "two"], in: folder) }
        #expect(harness.triggers(committed), "git commit wrote \(committed)")
        #expect(try await harness.scanAfter(committed).staged.totalCount == 0)

        let switched = try await writes.during { try fixture.run(["checkout", "-q", "-b", "switched"], in: folder) }
        #expect(harness.triggers(switched), "git checkout wrote \(switched)")
        #expect(try await harness.scanAfter(switched).branch == "switched")
    }

    @Test func aLinkedWorktreeIsScannedAfterAddCommitAndCheckout() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        try fixture.run(["worktree", "add", "-q", "-b", "linked", fixture.root + "/linked"])
        let harness = await GitMonitorHarness(fixture, toplevel: fixture.real + "/linked")
        let first = try await harness.start()
        #expect(first.isWorktree && first.branch == "linked")
        #expect(harness.watchers.watched.sorted { $0.joined() < $1.joined() } == [[fixture.real + "/linked"], [fixture.real + "/repo/.git"]])
        try await expectAddCommitCheckout(harness, in: "linked")
        await harness.stop()
    }

    @Test func aSubmoduleIsScannedAfterAddCommitAndCheckout() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        try fixture.home.folder("lib")
        try fixture.run(["init", "-q", "-b", "main"], in: "lib")
        fixture.write("lib/a.txt", "lib\n")
        try fixture.run(["add", "."], in: "lib")
        try fixture.run(["commit", "-q", "-m", "lib"], in: "lib")
        try fixture.run(["-c", "protocol.file.allow=always", "submodule", "add", "-q", fixture.real + "/lib", "mod"])
        try fixture.run(["commit", "-q", "-m", "mod"])
        let harness = await GitMonitorHarness(fixture, toplevel: fixture.real + "/repo/mod")
        let first = try await harness.start()
        #expect(first.submoduleParentName == "repo" && first.branch == "main")
        #expect(harness.filter?.gitDirectory == fixture.real + "/repo/.git/modules/mod")
        try await expectAddCommitCheckout(harness, in: "repo/mod")
        await harness.stop()
    }

    @Test func anotherWorktreesWorkDoesNotScanALinkedWorktree() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        try fixture.run(["worktree", "add", "-q", "-b", "linked", fixture.root + "/linked"])
        try fixture.run(["worktree", "add", "-q", "-b", "other", fixture.root + "/other"])
        let harness = await GitMonitorHarness(fixture, toplevel: fixture.real + "/linked")
        _ = try await harness.start()
        let writes = try await GitWrites(fixture.real)

        for folder in ["other", "repo"] {
            let edited = try await writes.during { fixture.write(folder + "/a.txt", "\(folder)\n") }
            #expect(!harness.triggers(edited), "editing in \(folder) wrote \(edited)")
            let added = try await writes.during { try fixture.run(["add", "a.txt"], in: folder) }
            #expect(!harness.triggers(added), "git add in \(folder) wrote \(added)")
        }

        // A branch switch there changes the worktree list this status carries, so it scans.
        let switched = try await writes.during { try fixture.run(["checkout", "-q", "-b", "elsewhere"], in: "other") }
        #expect(harness.triggers(switched), "git checkout in other wrote \(switched)")
        let status = try await harness.scanAfter(switched)
        #expect(status.worktrees.first { $0.path.hasSuffix("/other") }?.branch == "elsewhere")
        await harness.stop()
    }
}
#endif
