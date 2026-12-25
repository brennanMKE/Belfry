// HandoffKeeperTests.swift

import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
import BelfryPTYShim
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

/// Until `pid` (not this process's child) has exited, watched as the host watches a shell it took
/// back from a keeper: a kqueue `NOTE_EXIT` on macOS, a pidfd on Linux.
func awaitExit(of pid: Int32, _ what: String) async throws {
    var watch: Int32 = -1
    let result = belfry_pty_watch_exit(pid, &watch)
    if result == ESRCH { return }
    #expect(result == 0, "can't watch \(what)")
    guard result == 0 else { return }
    let exited = ExitSignal()
    let source = DispatchSource.makeReadSource(fileDescriptor: watch, queue: .global())
    source.setEventHandler { if belfry_exit_watch_fired(watch) == 1 { exited.fire() } }
    source.setCancelHandler { close(watch) }
    source.resume()
    defer { source.cancel() }
    try await withHangGuard(HostUnderTest.guardLimit, what) { await exited.wait() }
}

func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

/// Keeper sockets in a host's run folder.
func keeperSockets(_ host: HostUnderTest) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: host.folder.appendingPathComponent("run").path)) ?? []
    return names.filter { $0.hasPrefix(HandoffKeeper.socketPrefix) && $0.hasSuffix(HandoffKeeper.socketSuffix) }
}

/// The number right after the first `prefix` in `lines` that a number follows. Other lines can
/// hold `prefix` without one (on Linux the host's log lines are in `lines` too, such as "can't
/// release a hand-off keeper (a build before 0.4.1)").
func number(after prefix: String, in lines: String) -> Int32? {
    var rest = lines[...]
    while let range = rest.range(of: prefix) {
        if let number = Int32(rest[range.upperBound...].prefix { $0.isNumber }) { return number }
        rest = rest[range.upperBound...]
    }
    return nil
}

/// Keepers a test made, ended (SIGTERM, by pid) if the test stops before they go by themselves:
/// a keeper holds its shells for minutes.
final class KeeperCleanup: Sendable {
    private let pids = Mutex<[Int32]>([])

    func add(_ pid: Int32?) {
        if let pid { pids.withLock { $0.append(pid) } }
    }

    func run() {
        for pid in pids.withLock({ $0 }) where isAlive(pid) { kill(pid, SIGTERM) }
    }
}

/// Issue 0237: a hand-off's new image that crashes, exits or hangs before it serves leaves its
/// terminals with a keeper, and the next start takes them back. These run the real
/// `belfry-host-beta` and exercise the keeper on macOS (kqueue, LOCAL_PEERPID, proc_pidinfo) and
/// on Linux (pidfd, SO_PEERCRED, TIOCGSID) alike.
@Suite(.timeLimit(.minutes(2)), .serialized)
struct HandoffKeeperTests {
    /// The keeper's pid from the host's lines, once `marker` has been printed.
    func keeperPID(_ host: HostUnderTest, after marker: String) async throws -> Int32 {
        try await host.lines.wait("a line with \(marker)<pid>") { number(after: marker, in: $0.joined(separator: "\n")) != nil }
        return try #require(number(after: marker, in: await host.lines.text))
    }

    @Test func aNormalHandOffLeavesNoKeeperBehind() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"]))

        let handoff = try await host.cli(["handoff"])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        try await host.ready(2)
        let keeper = try await keeperPID(host, after: "hand-off keeper ")
        try await host.lines.wait("keeper released") { $0.contains { $0.hasSuffix("hand-off keeper \(keeper) released") } }
        try await awaitExit(of: keeper, "the keeper's exit")
        #expect(keeperSockets(host).isEmpty)
        #expect(try await client.serverStatus().handoffs == 1)

        let stream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await stream.send(.input(Data("after\n".utf8)))
        _ = try await collect(stream) { _, text in text.components(separatedBy: "after").count > 2 }
        await stream.close()
    }

    /// The image crashes (SIGKILL) right after adopting; the keeper holds every shell, and the next
    /// start takes them back with their ids, pids, scrollback and secrets.
    @Test func aCrashAfterTheExecLeavesTheShellsForTheNextStart() async throws {
        try await failedImageIsTakenBack(failure: "crash-in-adopt") { host in
            #expect(host.process.terminationReason == .uncaughtSignal && host.process.terminationStatus == SIGKILL)
        }
    }

    /// Handed off by an image without keepers (0.4.0, played by a script that answers the check
    /// without features), the new image forks its own keeper first thing; a crash after that is
    /// taken back the same way.
    @Test func aCrashAfterAHandOffFromAnImageWithoutKeepersIsTakenBackToo() async throws {
        try await failedImageIsTakenBack(failure: "crash-in-adopt", fromOlderImage: true) { host in
            #expect(host.process.terminationReason == .uncaughtSignal && host.process.terminationStatus == SIGKILL)
        }
    }

    @Test func anImageThatExitsBeforeServingLeavesTheShellsForTheNextStart() async throws {
        try await failedImageIsTakenBack(failure: "exit-before-serving") { host in
            #expect(host.process.terminationReason == .exit && host.process.terminationStatus == 1)
        }
    }

    /// The image hangs: the keeper keeps holding while it lives, says so once, and when it is
    /// killed the next start takes the shells back.
    @Test func aHungImageIsHeldUntilItEndsThenTakenBack() async throws {
        try await failedImageIsTakenBack(failure: "hang-before-serving",
                                         environment: [HandoffKeeper.serveWarningVariable: "50"]) { host in
            #expect(host.process.terminationReason == .uncaughtSignal)
        } whileFailed: { host, keeper, shells in
            try await host.lines.wait("the keeper's warning") { $0.contains { $0.contains("hasn't served after") } }
            #expect(host.process.isRunning && isAlive(keeper) && shells.allSatisfy(isAlive))
            #expect(kill(host.pid, SIGKILL) == 0)
        }
    }

    /// A script that answers the hand-off check as 0.4.0 does (no features), refuses
    /// `--handoff-keeper` as 0.4.0 would, and otherwise runs the real host.
    static func olderCandidate(in folder: URL) -> String {
        let path = folder.appendingPathComponent("older-host").path
        let script = """
            #!/bin/sh
            if [ "$1" = "\(Handoff.checkFlag)" ]; then echo '\(Handoff.checkAnswer(variant: "beta"))'; exit 0; fi
            for argument in "$@"; do [ "$argument" = "\(Handoff.keeperFlag)" ] && exit 64; done
            exec '\(HostUnderTest.host)' "$@"

            """
        #expect(FileManager.default.createFile(atPath: path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]))
        return path
    }

    func failedImageIsTakenBack(failure: String, environment: [String: String] = [:], fromOlderImage: Bool = false,
                                check: (HostUnderTest) -> Void,
                                whileFailed: ((HostUnderTest, Int32, [Int32]) async throws -> Void)? = nil) async throws {
        let cleanup = KeeperCleanup()
        defer { cleanup.run() }
        let first = try HostUnderTest(environment: environment.merging([BelfryHostMain.testFailureVariable: failure]) { $1 })
        first.removesFolder = false
        defer { first.stop() }
        try await first.ready(1)
        let client = first.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"], labels: ["role": "cat"]))
        let waiter = try await client.create(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; echo got-$x; exit 5"]))
        let catStream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await catStream.send(.input(Data("before\n".utf8)))
        _ = try await collect(catStream) { _, text in text.components(separatedBy: "before").count > 2 }
        await catStream.close()
        let before = try await client.terminals(labels: [:])
        let shells = before.compactMap(\.pid)
        #expect(shells.count == 2)
        let instance = try await client.serverStatus().instanceID

        let admin = first.client(BelfryLocalAdmin.client)
        _ = try await admin.handoff(LocalHandoffRequest(executable: fromOlderImage ? Self.olderCandidate(in: first.folder) : nil))
        try await first.lines.wait("the failure") { $0.contains { $0.contains("\(BelfryHostMain.testFailureVariable)=\(failure)") } }
        let marker = "belfry-host hand-off keeper "
        if let whileFailed {
            let keeper = try await keeperPID(first, after: marker)
            cleanup.add(keeper)
            try await whileFailed(first, keeper, shells)
        }
        try await first.exited()
        check(first)
        try await first.lines.wait("the keeper holding") { $0.contains { $0.contains("terminals at") } }
        let keeper = try #require(number(after: marker, in: await first.lines.text))
        cleanup.add(keeper)
        #expect(isAlive(keeper) && shells.allSatisfy(isAlive))
        let sockets = keeperSockets(first)
        #expect(sockets == ["keeper.\(keeper).sock"])
        var info = stat()
        #expect(lstat(first.folder.appendingPathComponent("run/keeper.\(keeper).sock").path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600 && info.st_uid == getuid())
        #expect(lstat(first.folder.appendingPathComponent("run").path, &info) == 0 && info.st_mode & 0o777 == 0o700)

        // The next start, without the failure, takes them back.
        let second = try HostUnderTest(folder: first.folder)
        defer { second.stop() }
        try await second.ready(1)
        try await second.lines.wait("taken back") {
            $0.contains { $0.contains("taken back from hand-off keeper \(keeper)") && $0.contains("2 running and 0 ended") }
        }
        try await second.lines.wait("keeper released") { $0.contains { $0.hasSuffix("hand-off keeper \(keeper) released") } }
        try await awaitExit(of: keeper, "the keeper's exit")
        #expect(keeperSockets(second).isEmpty)

        let again = second.client()
        let after = try await again.terminals(labels: [:])
        #expect(after.map(\.id) == before.map(\.id) && after.map(\.pid) == before.map(\.pid))
        #expect(after.map(\.labels) == before.map(\.labels) && after.map(\.state) == [.running, .running])
        #expect(try await again.serverStatus().instanceID == instance)
        #expect(shells.allSatisfy(isAlive))

        let catAgain = try await again.attach(cat.terminal.id, role: .controller, secret: nil)
        let (replayed, _) = try await collect(catAgain) { frame, _ in frame == .replayEnd }
        #expect(replayed.contains("before"))
        try await catAgain.send(.input(Data("after\n".utf8)))
        _ = try await collect(catAgain) { _, text in text.components(separatedBy: "after").count > 2 }
        await catAgain.close()

        // Its status secret still works. Not its parent's any more, the shell's exit reports 129.
        let report = TerminalStatus(schema: "test/1", body: "{\"ok\":true}")
        try await again.setStatus(waiter.terminal.id, report, secret: waiter.secrets.status.value)
        let waiterStream = try await again.attach(waiter.terminal.id, role: .controller, secret: nil)
        try await waiterStream.send(.input(Data("go\n".utf8)))
        let (text, last) = try await collect(waiterStream) { frame, _ in isExit(frame) }
        #expect(text.contains("got-go"))
        guard case .exited(let code, _) = last else { Issue.record("no exit after taking it back"); return }
        #expect(code == 129)
        await waiterStream.close()
        try await awaitExit(of: shells[1], "the waiter's exit")

        // A build that can't adopt non-children is refused; this one keeps them across a hand-off.
        let older = second.folder.appendingPathComponent("older-host").path
        let script = "#!/bin/sh\necho '\(Handoff.checkAnswer(variant: "beta"))'\n"
        #expect(FileManager.default.createFile(atPath: older, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]))
        let refused = try await second.cli(["handoff", "--executable", older])
        #expect(refused.exitCode == .failed && refused.stderr.contains("took back from a hand-off keeper"), "\(refused.stderr)")
        let handoff = try await second.cli(["handoff"])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        try await second.ready(2)
        #expect(try await again.terminals(labels: [:]).map(\.state) == [.running, .exited(code: 129)])
        let catLast = try await again.attach(cat.terminal.id, role: .controller, secret: nil)
        try await catLast.send(.input(Data("later\n".utf8)))
        _ = try await collect(catLast) { _, text in text.components(separatedBy: "later").count > 2 }
        await catLast.close()

        second.stop()
        try await awaitExit(of: shells[0], "the cat's exit once its host stopped")
    }

    /// With nobody to take them, the keeper lets go after its bound and the shells end.
    @Test func aKeeperNobodyTakesFromGivesUpAfterItsBound() async throws {
        let cleanup = KeeperCleanup()
        defer { cleanup.run() }
        let host = try HostUnderTest(environment: [BelfryHostMain.testFailureVariable: "crash-in-adopt",
                                                   HandoffKeeper.orphanTimeoutVariable: "200"])
        defer { host.stop() }
        try await host.ready(1)
        let cat = try await host.client().create(LocalCreateRequest(arguments: ["/bin/cat"]))
        let shell = try #require(cat.terminal.pid)
        _ = try await host.client(BelfryLocalAdmin.client).handoff(LocalHandoffRequest())
        try await host.exited()
        let keeper = try await keeperPID(host, after: "belfry-host hand-off keeper ")
        cleanup.add(keeper)
        try await host.lines.wait("the keeper letting go") { $0.contains { $0.contains("letting go") } }
        try await awaitExit(of: keeper, "the keeper's exit")
        try await awaitExit(of: shell, "the shell's exit once the keeper let go")
        #expect(keeperSockets(host).isEmpty)
    }

    /// A candidate from before keepers (it lists no features) is handed off to as before: this
    /// image forks no keeper and passes no `--handoff-keeper` (the script would exit 64). What it
    /// runs here is this build, which then keeps itself (`spawnForAdoption`) and lets go once it serves.
    @Test func anOlderCandidateIsHandedOffToWithoutAKeeper() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"]))
        let older = Self.olderCandidate(in: host.folder)
        #expect(try Handoff.checkCandidate(older, variant: "beta").isEmpty)

        let handoff = try await host.cli(["handoff", "--executable", older])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        try await host.ready(2)
        #expect(try await client.serverStatus().handoffs == 1)
        let keeper = try await keeperPID(host, after: "hand-off keeper ")
        try await host.lines.wait("keeper released") { $0.contains { $0.hasSuffix("hand-off keeper \(keeper) released") } }
        try await awaitExit(of: keeper, "the keeper's exit")
        #expect(keeperSockets(host).isEmpty)
        let stream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await stream.send(.input(Data("still\n".utf8)))
        _ = try await collect(stream) { _, text in text.components(separatedBy: "still").count > 2 }
        await stream.close()
    }

    /// An exec that fails after the keeper started releases it before the host serves on.
    @Test func aFailedExecReleasesTheKeeper() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"]))
        let vanishing = host.folder.appendingPathComponent("vanishing-host").path
        let script = "#!/bin/sh\necho '\(Handoff.checkAnswer(variant: "beta"))'\necho '\(Handoff.featureLine(Handoff.keeperFeature))'\nrm -f \"$0\"\n"
        #expect(FileManager.default.createFile(atPath: vanishing, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]))

        _ = try await host.client(BelfryLocalAdmin.client).handoff(LocalHandoffRequest(executable: vanishing))
        try await host.ready(2)
        try await host.lines.wait("hand-off failed line") { $0.contains { $0.contains("hand-off failed: exec") } }
        let line = try #require(await host.lines.text.split(separator: "\n").first { $0.contains("hand-off failed: exec") })
        #expect(line.contains("; hand-off keeper ") && line.hasSuffix(" released; serving on"), "\(line)")
        let keeper = try #require(number(after: "; hand-off keeper ", in: String(line)))
        try await awaitExit(of: keeper, "the keeper's exit")
        #expect(keeperSockets(host).isEmpty)

        let stream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await stream.send(.input(Data("again\n".utf8)))
        _ = try await collect(stream) { _, text in text.components(separatedBy: "again").count > 2 }
        await stream.close()
    }

    /// The check answers an older host exactly as before, and lists features only when asked.
    @Test func theCheckListsFeaturesOnlyWhenAsked() async throws {
        func check(_ environment: [String: String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: HostUnderTest.host)
            process.arguments = [Handoff.checkFlag, String(Handoff.formatVersion)]
            var merged = ProcessInfo.processInfo.environment
            merged[Handoff.checkFeaturesVariable] = nil
            process.environment = merged.merging(environment) { $1 }
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        guard FileManager.default.isExecutableFile(atPath: HostUnderTest.host) else { throw HostUnderTestError.notBuilt }
        #expect(try check([:]) == Handoff.checkAnswer(variant: "beta") + "\n")
        #expect(try check([Handoff.checkFeaturesVariable: "1"])
                == Handoff.checkAnswer(variant: "beta") + "\n" + Handoff.featureLine("keeper") + "\n" + Handoff.featureLine("non-child") + "\n")
        #expect(try Handoff.checkCandidate(HostUnderTest.host, variant: "beta") == ["keeper", "non-child"])
    }
}

@Suite struct HandoffKeeperUnitTests {
    @Test func parsesTheKeeperFlagAndDropsItWhenPassingArgumentsOn() throws {
        let options = try HostOptions.parse(["--local-only", "--adopt-fd", "7", "--handoff-keeper", "9:1234"], variant: .beta)
        #expect(options.handoffKeeper == HandoffKeeper(channel: 9, pid: 1234))
        #expect(throws: HostOptions.ParseError.badValue("--handoff-keeper", "2:1234")) {
            try HostOptions.parse(["--handoff-keeper", "2:1234"], variant: .beta)
        }
        #expect(HostOptions.withoutAdoption(["--port", "1", "--adopt-fd", "5", "--handoff-keeper", "9:1234", "--local-only"])
                == ["--port", "1", "--local-only"])
    }

    /// What an image without a keeper from its predecessor reads to start its own: the orphans,
    /// without moving the state file's offset.
    @Test func peekingReadsTheOrphansAndLeavesTheFileWhereItWas() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let orphans = [HandoffOrphan(pid: 41, masterFD: 9), HandoffOrphan(pid: 42, masterFD: 11)]
        let fd = try Handoff.writeState(Data("payload".utf8), orphans: orphans, in: folder)
        #expect(Handoff.peekOrphans(fd: fd) == orphans)
        guard case .state(let payload, let read) = Handoff.readState(fd: fd) else {
            Issue.record("the state didn't read after a peek")
            return
        }
        #expect(payload == Data("payload".utf8) && read == orphans)
        var pipe: [Int32] = [0, 0]
        #expect(makePipe(&pipe) == 0)
        defer { close(pipe[0]); close(pipe[1]) }
        #expect(Handoff.peekOrphans(fd: pipe[0]) == nil)
    }

    /// The receiving side's checks: a socket listened on by another process than its name says is
    /// refused and left alone, one nobody listens on is removed, and one whose keeper doesn't
    /// answer (its host still lives) is left alone.
    @Test func takingChecksWhoListens() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try #require(HandoffKeeper.folder(data: folder))
        #expect(HandoffKeeper.folder(data: folder)?.path == run.path)

        func listener(_ name: String, listening: Bool) throws -> Int32 {
            #if canImport(Glibc)
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            #else
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            #endif
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = run.appendingPathComponent(name).path
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                let bytes = Array(path.utf8) + [0]
                raw.copyBytes(from: bytes.prefix(raw.count))
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            #expect(bound == 0)
            if listening { #expect(listen(fd, 4) == 0) }
            return fd
        }
        let impostor = try listener("keeper.\(getppid()).sock", listening: true)
        defer { close(impostor) }
        let stale = try listener("keeper.2.sock", listening: false)
        close(stale)
        let silent = try listener("keeper.\(getpid()).sock", listening: true)
        defer { close(silent) }

        let (taken, notes) = HandoffKeeper.take(from: run, timeout: .milliseconds(100))
        #expect(taken == nil)
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: run.path)) ?? [])
        #expect(names == ["keeper.\(getppid()).sock", "keeper.\(getpid()).sock"])
        #expect(notes.contains { $0.contains("keeper \(getppid())") && $0.contains(String(cString: strerror(EPERM))) }, "\(notes)")
        #expect(notes.contains { $0.contains("removed") && $0.contains("keeper.2.sock") }, "\(notes)")
        #expect(notes.contains { $0.contains("keeper \(getpid()) didn't answer") }, "\(notes)")

        // A folder others can enter is no place for keepers.
        #expect(chmod(run.path, 0o755) == 0)
        #expect(HandoffKeeper.folder(data: folder) == nil)
    }

    /// A shell that isn't this process's child is adopted only if it leads its PTY's session, and
    /// its exit reports `unknownStatus`.
    @Test func aNonChildIsAdoptedOnlyAsItsPTYsSessionLeader() async throws {
        let (master, pid) = try AdoptedExitTests().spawnWithoutWatch("read x; exit 3")
        defer {
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
        }
        #expect(belfry_pty_session_leader(master, pid) == 0)
        #expect(belfry_pty_session_leader(master, getpid()) == EPERM)
        #expect(throws: PTYProcess.AdoptError.notItsSession(EPERM)) { try PTYProcess(adoptingNonChild: master, pid: getpid()) }
        let process = try PTYProcess(adoptingNonChild: master, pid: pid)
        process.write(Data("\n".utf8))
        let exit = try await AdoptedExitTests().exit(of: process)
        #expect(exit?.code == 129 && exit?.signal == nil)
    }
}
