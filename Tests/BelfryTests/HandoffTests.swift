// HandoffTests.swift

import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
import BelfryServer
@testable import BelfryShell
import BelfryWeb
import BelfryPTYShim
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

func makePipe(_ fds: inout [Int32]) -> Int32 {
    fds.withUnsafeMutableBufferPointer { pipe($0.baseAddress!) }
}

@Suite struct HandoffFileTests {
    func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bh-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    @Test func roundTripsThroughAnUnlinkedPrivateFile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let orphans = [HandoffOrphan(pid: 41, masterFD: 12), HandoffOrphan(pid: 42, masterFD: 14)]
        let payload = Data("secret state".utf8)
        let fd = try Handoff.writeState(payload, orphans: orphans, in: folder)
        var info = stat()
        #expect(fstat(fd, &info) == 0)
        #expect(info.st_nlink == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(Handoff.readState(fd: fd) == .state(payload, orphans: orphans))
    }

    @Test func aNewerFormatStillYieldsTheOrphans() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let orphans = [HandoffOrphan(pid: 7, masterFD: 9)]
        let fd = try Handoff.writeState(Data("x".utf8), orphans: orphans, in: folder, version: 99)
        #expect(Handoff.readState(fd: fd) == .orphansOnly(orphans, "unknown hand-off format 99"))
    }

    @Test func refusesAnythingElse() throws {
        var pipe: [Int32] = [0, 0]
        #expect(makePipe(&pipe) == 0)
        _ = SystemCall.write(pipe[1], "hello", 5)
        close(pipe[1])
        guard case .unreadable = Handoff.readState(fd: pipe[0]) else {
            Issue.record("a pipe of junk was read as a hand-off")
            return
        }
    }

    @Test func versionFlagsAskForTheVersion() {
        #expect(throws: HostOptions.ParseError.version) { try HostOptions.parse(["--version"], variant: .prod) }
        #expect(throws: HostOptions.ParseError.version) { try HostOptions.parse(["-v"], variant: .beta) }
        #expect(HostOptions.usage(.prod).contains("--version"))
    }

    @Test func parsesTheAdoptionFlagAndDropsItWhenPassingArgumentsOn() throws {
        let options = try HostOptions.parse(["--local-only", "--adopt-fd", "7"], variant: .beta)
        #expect(options.adoptFD == 7)
        #expect(throws: HostOptions.ParseError.badValue("--adopt-fd", "1")) { try HostOptions.parse(["--adopt-fd", "1"], variant: .beta) }
        #expect(HostOptions.withoutAdoption(["--port", "1", "--adopt-fd", "5", "--local-only"]) == ["--port", "1", "--local-only"])
    }

    @Test func adoptionRefusesWhatIsNotAChildOnAPTY() throws {
        var pipe: [Int32] = [0, 0]
        #expect(makePipe(&pipe) == 0)
        defer { close(pipe[0]); close(pipe[1]) }
        #expect(throws: PTYProcess.AdoptError.badMaster) { try PTYProcess(adopting: pipe[0], pid: 1) }
        let master = open("/dev/ptmx", O_RDWR | O_NOCTTY)
        #expect(master >= 0)
        defer { close(master) }
        #expect(throws: PTYProcess.AdoptError.notAChild) { try PTYProcess(adopting: master, pid: 1) }
    }
}

/// What a new image does with the shells it inherits (issue 0167): the old image's exit watches
/// (kqueue, pidfd) were close-on-exec, so it watches each pid afresh; one that exited during the
/// swap is reaped with its real status.
@Suite(.timeLimit(.minutes(1)))
struct AdoptedExitTests {
    /// A shell on a PTY, as the previous image left it across exec: its exit watch closed.
    func spawnWithoutWatch(_ script: String) throws -> (master: Int32, pid: pid_t) {
        var master: Int32 = -1
        var pid: pid_t = 0
        var watch: Int32 = -1
        let argv: [UnsafeMutablePointer<CChar>?] = ["/bin/sh", "-c", script].map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = (["PATH=/usr/bin:/bin"] as [String]).map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let result = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer in
                belfry_pty_spawn("/bin/sh", argvBuffer.baseAddress, envpBuffer.baseAddress, "/", 80, 24, 0, 0,
                                 &master, &pid, &watch)
            }
        }
        try #require(result == 0)
        #expect(fcntl(watch, F_GETFD) & FD_CLOEXEC != 0)
        close(watch)
        return (master, pid)
    }

    func exit(of process: PTYProcess) async throws -> (code: Int32, signal: Int32?)? {
        try await withHangGuard(.seconds(30), "the adopted shell's exit") {
            for await event in process.events {
                if case .exited(let code, let signal) = event { return (code, signal) }
            }
            return nil
        }
    }

    @Test func aShellThatExitedDuringTheSwapIsReapedWithItsCode() async throws {
        let (master, pid) = try spawnWithoutWatch("exit 7")
        // Until it is a zombie, without reaping it: it ended while no image was watching.
        var info = siginfo_t()
        var waited: Int32
        repeat {
            waited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
        } while waited < 0 && errno == EINTR
        #expect(waited == 0)
        let process = try PTYProcess(adopting: master, pid: pid)
        let ended = try await exit(of: process)
        #expect(ended?.code == 7 && ended?.signal == nil)
        var status: Int32 = 0
        #expect(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD)
    }

    @Test func anAdoptedShellIsWatchedAfresh() async throws {
        let (master, pid) = try spawnWithoutWatch("read x; exit 4")
        var watch: Int32 = -1
        #expect(belfry_pty_watch_exit(pid, &watch) == 0)
        #expect(fcntl(watch, F_GETFD) & FD_CLOEXEC != 0)
        #expect(belfry_exit_watch_fired(watch) == 0)
        close(watch)
        let process = try PTYProcess(adopting: master, pid: pid)
        process.write(Data("\n".utf8))
        let ended = try await exit(of: process)
        #expect(ended?.code == 4 && ended?.signal == nil)
    }

    @Test func anAdoptedShellKilledBySignalReportsTheSignal() async throws {
        let (master, pid) = try spawnWithoutWatch("read x")
        let process = try PTYProcess(adopting: master, pid: pid)
        #expect(kill(pid, SIGKILL) == 0)
        let ended = try await exit(of: process)
        #expect(ended?.code == 128 + SIGKILL && ended?.signal == SIGKILL)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ShellProviderHandoffTests {
    let client = ClientIdentity.local("test")

    func makeProvider() -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    func output(_ attachment: any TerminalAttachment, until done: (StreamFrame, String) -> Bool) async -> String {
        var text = ""
        for await frame in attachment.frames {
            if case .output(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
            if done(frame, text) { break }
        }
        return text
    }

    @Test func preparingEndsStreamsAndRefusesNewWorkUntilCancelled() async throws {
        let provider = makeProvider()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"], labels: ["k": "v"]), for: client)
        let id = created.terminal.id
        let attachment = try await provider.attach(id, role: .controller, for: client)
        let observer = try await provider.attach(id, role: .observer, for: client)
        await attachment.receive(.input(Data("one\n".utf8)))
        _ = await output(attachment) { _, text in text.components(separatedBy: "one").count > 2 }

        let state = await provider.prepareHandoff()
        var last: StreamFrame?
        for await frame in attachment.frames { last = frame }
        #expect(last == .error(ShellProvider.restartingReason))
        // The hand-off waits for the servers to detach the ended streams, up to a limit.
        await attachment.detach()
        let waiting = Task { await provider.waitForEndedStreams(upTo: .seconds(30)) }
        await observer.detach()
        #expect(await waiting.value == 0)
        let terminal = try #require(state.terminals.first)
        #expect(terminal.info.id == id && terminal.info.labels == ["k": "v"] && terminal.secrets == created.secrets)
        #expect(terminal.masterFD != nil && state.orphans == [HandoffOrphan(pid: created.terminal.pid!, masterFD: terminal.masterFD!)])
        #expect(String(decoding: terminal.scrollback, as: UTF8.self).contains("one"))
        await #expect(throws: PTYProviderError.conflict(ShellProvider.restartingReason)) {
            _ = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: client)
        }
        await #expect(throws: PTYProviderError.conflict(ShellProvider.restartingReason)) {
            _ = try await provider.attach(id, role: .observer, for: client)
        }

        await provider.cancelHandoff()
        let again = try await provider.attach(id, role: .controller, for: client)
        await again.receive(.input(Data("two\n".utf8)))
        _ = await output(again) { _, text in text.components(separatedBy: "two").count > 2 }
        try await provider.terminate(id, by: client)
        _ = await output(again) { frame, _ in if case .exited = frame { true } else { false } }
    }

    @Test func waitingForEndedStreamsStopsAtItsLimit() async throws {
        let provider = makeProvider()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: client)
        let attachment = try await provider.attach(created.terminal.id, role: .controller, for: client)
        _ = await provider.prepareHandoff()
        #expect(await provider.waitForEndedStreams(upTo: .milliseconds(100)) == 1)
        await attachment.detach()
        await provider.cancelHandoff()
        let again = try await provider.attach(created.terminal.id, role: .controller, for: client)
        try await provider.terminate(created.terminal.id, by: client)
        _ = await output(again) { frame, _ in if case .exited = frame { true } else { false } }
    }

    @Test func aStateRoundTripsThroughAPropertyList() async throws {
        let provider = makeProvider()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; exit 3"]), for: client)
        let attachment = try await provider.attach(created.terminal.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        _ = await output(attachment) { frame, _ in if case .exited = frame { true } else { false } }
        let state = await provider.prepareHandoff()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try encoder.encode(state))
        #expect(decoded.terminals.map(\.info) == state.terminals.map(\.info))
        #expect(decoded.terminals.first?.masterFD == nil && decoded.terminals.first?.info.state == .exited(code: 3))
        #expect(decoded.orphans.isEmpty && decoded.exits == state.exits)

        let restored = makeProvider()
        let adoption = await restored.adopt(decoded)
        #expect(adoption == ShellProvider.HandoffAdoption(ended: [created.terminal.id]))
        #expect(await restored.terminals().map(\.id) == [created.terminal.id])
        #expect(await restored.secrets(for: created.terminal.id) == created.secrets)
        await provider.cancelHandoff()
    }
}

/// Runs the real `belfry-host-beta` built by `swift build`, so its exec replaces a real process.
final class HostUnderTest: @unchecked Sendable {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// `BELFRY_TEST_BIN_DIR` points elsewhere when the runner was built on another machine (a
    /// cross-compiled runner on a Linux host), else this checkout's debug build.
    static let bin = ProcessInfo.processInfo.environment["BELFRY_TEST_BIN_DIR"].map { URL(fileURLWithPath: $0) }
        ?? root.appendingPathComponent(".build/debug")
    static let host = bin.appendingPathComponent("belfry-host-beta").path
    static let cli = bin.appendingPathComponent("belfry-beta").path

    /// The hang guard on each wait for the host: generous, so it only ever ends a hang.
    static let guardLimit = Duration.seconds(30)

    let folder: URL
    let process = Process()
    let lines = Lines()
    private let exit = ExitSignal()
    var socket: String { folder.appendingPathComponent("run/belfry.sock").path }
    var pid: Int32 { process.processIdentifier }

    actor Lines {
        private var all: [String] = []
        private var waiters: [(([String]) -> Bool, CheckedContinuation<Void, Never>)] = []

        func append(_ line: String) {
            all.append(line)
            let ready = waiters.filter { $0.0(all) }
            waiters.removeAll { $0.0(all) }
            ready.forEach { $0.1.resume() }
        }

        func wait(until condition: @escaping @Sendable ([String]) -> Bool) async {
            if condition(all) { return }
            await withCheckedContinuation { waiters.append((condition, $0)) }
        }

        /// `wait(until:)` with the hang guard; the host's output so far when it fires.
        func wait(_ what: String, until condition: @escaping @Sendable ([String]) -> Bool) async throws {
            do {
                try await withHangGuard(HostUnderTest.guardLimit, what) { await self.wait(until: condition) }
            } catch HangGuardError.timedOut(let what, _) {
                throw HangGuardError.timedOut(what, detail: "the host printed:\n\(text)")
            }
        }

        var text: String { all.joined(separator: "\n") }
    }

    /// Whether `stop()` removes the folder: not when a later host serves the same one.
    var removesFolder = true

    /// A host on a new temporary folder, or on `folder` (a second start of the same instance);
    /// `environment` is added to this process's.
    init(folder existing: URL? = nil, environment: [String: String] = [:]) throws {
        guard FileManager.default.isExecutableFile(atPath: Self.host), FileManager.default.isExecutableFile(atPath: Self.cli) else {
            throw HostUnderTestError.notBuilt
        }
        folder = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("bh-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !environment.isEmpty { process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        process.executableURL = URL(fileURLWithPath: Self.host)
        process.arguments = ["--local-only", "--no-advertise", "--api-off", "--port", "0",
                             "--data", folder.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        let exit = self.exit
        process.terminationHandler = { _ in exit.fire() }
        try process.run()
        // Not `FileHandle.bytes`: its reads are serialized process-wide, so a read waiting on
        // another pipe that has nothing to say holds back this host's lines until it does.
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let splitter = LineSplitter()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                continuation.finish()
                return
            }
            splitter.feed(data).forEach { continuation.yield($0) }
        }
        let lines = self.lines
        Task.detached {
            for await line in stream { await lines.append(line) }
        }
    }

    /// Until the host has printed its "local tier" line `count` times (once per image). Not the
    /// web UI's "listening" line: Linux hosts start with the web UI off.
    func ready(_ count: Int) async throws {
        try await lines.wait("local tier line \(count)") { $0.count { $0.hasPrefix("  local tier") } >= count }
    }

    /// Until the host process has exited.
    func exited() async throws {
        let exit = self.exit
        try await withHangGuard(Self.guardLimit, "the host's exit") { await exit.wait() }
    }

    /// SIGTERM, then SIGKILL if the host hasn't exited within the guard: never blocks for good.
    func stop() {
        if process.isRunning {
            process.terminate()
            if !exit.wait(for: Self.guardLimit) {
                kill(pid, SIGKILL)
                _ = exit.wait(for: Self.guardLimit)
            }
        }
        if removesFolder { try? FileManager.default.removeItem(at: folder) }
    }

    func client(_ name: String = "test") -> UnixSocketLocalTierClient {
        UnixSocketLocalTierClient(socketPath: socket, client: name)
    }

    func cli(_ arguments: [String]) async throws -> CLIOutput {
        let socket = self.socket
        return try await withHangGuard(Self.guardLimit, "belfry-beta \(arguments.joined(separator: " "))") {
            await BelfryCLI.run(arguments + ["--socket", socket], context: CLIContext(environment: [:], variant: .beta))
        }
    }

    /// The host's open fds by kind ("vnode", "kqueue", "ptmx", "pidfd", ...), sockets left out
    /// (clients come and go).
    func descriptors() -> [String: Int] {
        var counts: [String: Int] = [:]
        #if canImport(Darwin)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [:] }
        var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
        let used = infos.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        let names = [UInt32(PROX_FDTYPE_VNODE): "vnode", UInt32(PROX_FDTYPE_KQUEUE): "kqueue", UInt32(PROX_FDTYPE_PIPE): "pipe"]
        for info in infos.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) where info.proc_fdtype != UInt32(PROX_FDTYPE_SOCKET) {
            counts[names[info.proc_fdtype] ?? "\(info.proc_fdtype)", default: 0] += 1
        }
        #else
        let folder = "/proc/\(pid)/fd"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: folder + "/" + name) else { continue }
            if let kind = Self.linuxKind(target) { counts[kind, default: 0] += 1 }
        }
        #endif
        return counts
    }

    /// Whether a hand-off's new image holds the same fds as the image before it. On Linux the
    /// runtime makes its anon-inode fds (Dispatch's timerfds, eventfds, epolls, signalfds) lazily, so
    /// the new image may not have made them all yet: those may only be fewer. A leaked fd would
    /// be one more than before, kept across the exec.
    static func noneLeaked(before: [String: Int], after: [String: Int]) -> Bool {
        #if canImport(Darwin)
        return after == before
        #else
        let lazy = { (kind: String) in kind.hasPrefix("anon_inode:") }
        let exact = { (counts: [String: Int]) in counts.filter { !lazy($0.key) } }
        return exact(after) == exact(before)
            && after.allSatisfy { !lazy($0.key) || $0.value <= before[$0.key, default: 0] }
        #endif
    }

    /// What a `/proc/<pid>/fd` link names, by kind; nil for a socket.
    static func linuxKind(_ target: String) -> String? {
        if target.hasPrefix("socket:") { return nil }
        if target.hasPrefix("pidfd:") || target.contains("[pidfd]") { return "pidfd" }
        if target == "/dev/ptmx" || target.hasSuffix("/ptmx") { return "ptmx" }
        if target.hasPrefix("pipe:") { return "pipe" }
        if target.hasPrefix("anon_inode:") { return target }
        return "file"
    }
}

enum HostUnderTestError: Error {
    case notBuilt
}

/// Splits a pipe's bytes into lines; used from one serial readability handler only.
final class LineSplitter: @unchecked Sendable {
    private var pending = Data()

    func feed(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            lines.append(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }
}

/// Fires once the host process has exited; waits for that from async code or, bounded, from
/// synchronous code.
final class ExitSignal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))
    private let semaphore = DispatchSemaphore(value: 0)

    func fire() {
        let waiters = state.withLock { state in
            defer { state = (true, []) }
            return state.fired ? [] : state.waiters
        }
        waiters.forEach { $0.resume() }
        semaphore.signal()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }

    /// Whether the host exited within `limit`.
    func wait(for limit: Duration) -> Bool {
        if state.withLock({ $0.fired }) { return true }
        let (seconds, attoseconds) = limit.components
        let fired = semaphore.wait(timeout: .now() + .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))) == .success
        if fired { semaphore.signal() }
        return fired
    }
}

enum HangGuardError: Error, CustomStringConvertible {
    case timedOut(String, detail: String = "")

    var description: String {
        switch self {
        case .timedOut(let what, let detail): "hang guard: no \(what) in time" + (detail.isEmpty ? "" : "; \(detail)")
        }
    }
}

/// `body`'s result, or `HangGuardError` once `limit` passes (`CancellationError` if the test is
/// cancelled first). Either way `body` is cancelled but not awaited, so a wait that ignores
/// cancellation (a continuation, a blocking call) still ends.
func withHangGuard<T: Sendable>(_ limit: Duration, _ what: String,
                                _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let outcome = FirstOutcome<T>()
    let work = Task {
        do {
            outcome.finish(.success(try await body()))
        } catch {
            outcome.finish(.failure(error))
        }
    }
    let timer = Task {
        do {
            try await Task.sleep(for: limit)
        } catch {
            return
        }
        work.cancel()
        outcome.finish(.failure(HangGuardError.timedOut(what)))
    }
    defer { timer.cancel() }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { outcome.deliver(to: $0) }
    } onCancel: {
        work.cancel()
        outcome.finish(.failure(CancellationError()))
    }
}

/// The first of several results, handed to one continuation whichever arrives first.
final class FirstOutcome<T: Sendable>: Sendable {
    private let state = Mutex<(result: Result<T, any Error>?, continuation: CheckedContinuation<T, any Error>?)>((nil, nil))

    func finish(_ result: Result<T, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<T, any Error>? in
            if state.result != nil { return nil }
            state.result = result
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    func deliver(to continuation: CheckedContinuation<T, any Error>) {
        let finished = state.withLock { state -> Result<T, any Error>? in
            state.continuation = continuation
            return state.result
        }
        if let finished { continuation.resume(with: finished) }
    }
}

/// Output frames until `done`, through the local tier's stream, within the hang guard.
func collect(_ stream: any LocalTierStream, until done: @escaping @Sendable (StreamFrame, String) -> Bool)
    async throws -> (String, StreamFrame?) {
    try await withHangGuard(HostUnderTest.guardLimit, "frame that ends the collect") {
        var text = ""
        var last: StreamFrame?
        for try await frame in stream.frames {
            if case .output(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
            if case .replay(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
            last = frame
            if done(frame, text) { break }
        }
        return (text, last)
    }
}

func isExit(_ frame: StreamFrame) -> Bool {
    if case .exited = frame { true } else { false }
}

@Suite(.timeLimit(.minutes(2)), .serialized)
struct HostHandoffTests {
    @Test func aHandOffKeepsEveryTerminalAndItsSecrets() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let pid = host.pid

        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"], labels: ["role": "cat"]))
        let ended = try await client.create(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; echo bye; exit 3"]))
        let waiter = try await client.create(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; echo got-$x; exit 5"],
                                                                labels: ["role": "waiter"]))

        let catStream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await catStream.send(.input(Data("before\n".utf8)))
        _ = try await collect(catStream) { _, text in text.components(separatedBy: "before").count > 2 }
        let endedStream = try await client.attach(ended.terminal.id, role: .controller, secret: nil)
        try await endedStream.send(.input(Data("\n".utf8)))
        let (_, exit) = try await collect(endedStream) { frame, _ in isExit(frame) }
        #expect(exit.map(isExit) == true)
        await endedStream.close()
        let before = try await client.terminals(labels: [:])
        let admin = host.client(BelfryLocalAdmin.client)
        let setup = try await admin.webSetupCode(renew: false)
        #expect(setup.state == .available && setup.code != nil)

        let handoff = try await host.cli(["handoff", "--json"])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        let accepted = try BelfryJSON.decoder().decode(LocalHandoffResponse.self, from: handoff.stdoutData)
        #expect(accepted.pid == pid && accepted.running == 2 && accepted.handoffs == 0)
        #expect(accepted.executable == HostUnderTest.host)
        try await host.ready(2)

        // The open stream was told why it ended.
        let (_, closing) = try await collect(catStream) { frame, _ in frame == .error(ShellProvider.restartingReason) }
        #expect(closing == .error(ShellProvider.restartingReason))
        await catStream.close()

        let status = try await client.serverStatus()
        #expect(status.pid == pid && status.handoffs == 1 && host.process.isRunning)
        // The web setup code is carried across (issue 0035).
        #expect(try await admin.webSetupCode(renew: false) == setup)
        let after = try await client.terminals(labels: [:])
        #expect(after.map(\.id) == before.map(\.id))
        #expect(after.map(\.labels) == before.map(\.labels) && after.map(\.creator) == before.map(\.creator))
        #expect(after.map(\.state) == [.running, .exited(code: 3), .running])
        #expect(after.map(\.pid) == before.map(\.pid))

        // Scrollback replays and input still echoes.
        let again = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        let (replayed, _) = try await collect(again) { frame, _ in frame == .replayEnd }
        #expect(replayed.contains("before"))
        try await again.send(.input(Data("after\n".utf8)))
        _ = try await collect(again) { _, text in text.components(separatedBy: "after").count > 2 }
        await again.close()
        guard case .text(let endedOutput) = try await client.output(ended.terminal.id, TerminalOutputRequest()) else {
            Issue.record("no text output")
            return
        }
        #expect(endedOutput.text.contains("bye"))

        // The status secret handed out before still works; another doesn't.
        let report = TerminalStatus(schema: "test/1", body: "{\"ok\":true}")
        try await client.setStatus(waiter.terminal.id, report, secret: waiter.secrets.status.value)
        await #expect(throws: (any Error).self) {
            try await client.setStatus(waiter.terminal.id, report, secret: ended.secrets.status.value)
        }
        #expect(try await client.terminals(labels: ["role": "waiter"]).first?.status == report)

        // A child that exits after the hand-off is still reaped and reported.
        let waiterStream = try await client.attach(waiter.terminal.id, role: .controller, secret: nil)
        try await waiterStream.send(.input(Data("go\n".utf8)))
        let (text, last) = try await collect(waiterStream) { frame, _ in isExit(frame) }
        #expect(text.contains("got-go"))
        guard case .exited(let code, _) = last else { Issue.record("no exit after the hand-off"); return }
        #expect(code == 5)
        await waiterStream.close()
        // The exit frame goes out before the host rewrites its status file, which briefly holds a
        // temporary file open; this request waits behind that on the provider.
        #expect(try await client.terminals(labels: [:]).map(\.state) == [.running, .exited(code: 3), .exited(code: 5)])

        // A second hand-off, by signal, keeps the same set of fds: nothing leaks from image to image.
        let descriptors = host.descriptors()
        #if canImport(Darwin)
        #expect(descriptors["vnode", default: 0] >= 2 && descriptors["kqueue", default: 0] >= 1)
        #else
        // The cat's PTY master and its pidfd exit watch, made again by the new image.
        #expect(descriptors["ptmx", default: 0] >= 1 && descriptors["pidfd", default: 0] >= 1)
        #endif
        #expect(kill(pid, SIGUSR1) == 0)
        try await host.ready(3)
        #expect(try await client.serverStatus().handoffs == 2)
        #expect(try await admin.webSetupCode(renew: false) == setup)
        let afterward = host.descriptors()
        #expect(HostUnderTest.noneLeaked(before: descriptors, after: afterward), "\(descriptors) then \(afterward)")
        #expect(try await client.terminals(labels: [:]).map(\.state) == [.running, .exited(code: 3), .exited(code: 5)])
        #expect(host.process.isRunning && host.pid == pid)
    }

    /// Issue 0097: records and the instance id survive a hand-off; adopted terminals stay running.
    @Test func aHandOffKeepsTerminalRecordsRunningAndTheInstanceID() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"], labels: ["role": "cat"]))
        let ended = try await client.create(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; exit 3"]))
        let endedStream = try await client.attach(ended.terminal.id, role: .controller, secret: nil)
        try await endedStream.send(.input(Data("\n".utf8)))
        _ = try await collect(endedStream) { frame, _ in isExit(frame) }
        await endedStream.close()
        let ids = [cat.terminal.id, ended.terminal.id, "nope"]
        let before = try await client.terminalStatuses(ids)
        #expect(before.map(\.state) == [.running, .exited, .unknown])
        let instance = try #require(try await client.serverStatus().instanceID)

        let handoff = try await host.cli(["handoff"])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        try await host.ready(2)
        #expect(try await client.serverStatus().handoffs == 1)
        #expect(try await client.serverStatus().instanceID == instance)
        let after = try await client.terminalStatuses(ids)
        #expect(after.map(\.state) == [.running, .exited, .unknown])
        #expect(after[0].record?.labels == ["role": "cat"] && after[1].exitCode == 3 && after[1].endedAt == before[1].endedAt)
        let records = try Data(contentsOf: host.folder.appendingPathComponent(TerminalRecordStore.fileName))
        #expect(String(decoding: records, as: UTF8.self).contains(cat.terminal.id))
    }

    /// Issue 0229: a create's answer is remembered across a hand-off, so its repeat starts nothing.
    @Test func aRepeatedCreateAfterAHandOffAnswersTheSameTerminal() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let request = LocalCreateRequest(arguments: ["/bin/cat"], requestID: "0229-\(UUID().uuidString)")
        let first = try await client.create(request)
        let batch = BatchCreateTerminalsRequest(terminals: [CreateTerminalRequest()], requestID: "0229-batch")
        let firstBatch = try await client.createBatch(batch)
        #expect(try await client.terminals(labels: [:]).count == 2)

        let handoff = try await host.cli(["handoff"])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        try await host.ready(2)
        #expect(try await client.serverStatus().handoffs == 1)

        let again = try await client.create(request)
        #expect(again == first)
        #expect(try await client.createBatch(batch) == firstBatch)
        #expect(try await client.terminals(labels: [:]).map(\.id) == [first.terminal.id] + firstBatch.created.map(\.terminal.id))
        let fresh = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"], requestID: "0229-another"))
        #expect(fresh.terminal.id != first.terminal.id)
        #expect(!(await host.lines.text).contains(first.secrets.status.value))
    }

    @Test func aBinaryThatCantAdoptLeavesTheHostAsItWas() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"]))

        let echo = try await host.cli(["handoff", "--executable", "/bin/echo"])
        #expect(echo.exitCode == .failed && echo.stderr.contains("can't adopt"), "\(echo.stderr)")
        let missing = try await host.cli(["handoff", "--executable", "/nonexistent/belfry-host"])
        #expect(missing.exitCode == .failed && missing.stderr.contains("not an executable"), "\(missing.stderr)")

        // An agent's process is refused before any check.
        let agent = try await client.create(LocalCreateRequest(
            arguments: ["/bin/sh", "-c", "read x; exec \"$0\" handoff --socket \"$1\"", HostUnderTest.cli, host.socket]))
        let agentStream = try await client.attach(agent.terminal.id, role: .controller, secret: nil)
        try await agentStream.send(.input(Data("\n".utf8)))
        let (refusal, last) = try await collect(agentStream) { frame, _ in isExit(frame) }
        #expect(refusal.contains("can't pair, change devices or limits, read the web setup code or hand off"), "\(refusal)")
        guard case .exited(let code, _) = last else { Issue.record("the agent's CLI didn't exit"); return }
        #expect(code == 1)

        let status = try await client.serverStatus()
        #expect(status.pid == host.pid && (status.handoffs ?? 0) == 0)
        let stream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await stream.send(.input(Data("still\n".utf8)))
        _ = try await collect(stream) { _, text in text.components(separatedBy: "still").count > 2 }
        await stream.close()
        #expect(await host.lines.text.components(separatedBy: "  local tier").count == 2)
    }

    /// A binary that passes the check but is gone when exec runs: the host undoes the hand-off
    /// and serves on, with every terminal.
    @Test func aFailedExecServesOnAsBefore() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        let cat = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"]))
        let vanishing = host.folder.appendingPathComponent("vanishing-host").path
        let script = "#!/bin/sh\necho '\(Handoff.checkAnswer(variant: "beta"))'\nrm -f \"$0\"\n"
        #expect(FileManager.default.createFile(atPath: vanishing, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]))

        let admin = host.client(BelfryLocalAdmin.client)
        let accepted = try await admin.handoff(LocalHandoffRequest(executable: vanishing))
        #expect(accepted.executable == vanishing && accepted.running == 1)
        try await host.ready(2)
        try await host.lines.wait("hand-off failed line") { $0.contains { $0.contains("hand-off failed: exec") } }

        let status = try await client.serverStatus()
        #expect(status.pid == host.pid && (status.handoffs ?? 0) == 0)
        let stream = try await client.attach(cat.terminal.id, role: .controller, secret: nil)
        try await stream.send(.input(Data("again\n".utf8)))
        _ = try await collect(stream) { _, text in text.components(separatedBy: "again").count > 2 }
        await stream.close()

        // And a later hand-off still works.
        let handoff = try await host.cli(["handoff"])
        #expect(handoff.exitCode == .ok, "\(handoff.stderr)")
        #expect(try await client.serverStatus().handoffs == 1)
        #expect(try await client.terminals(labels: [:]).map(\.state) == [.running])
    }

    /// `belfry server stop`: refused from an agent's terminal; from outside, SIGTERM ends the
    /// host with exit status 0, which its LaunchAgent (`KeepAlive = { SuccessfulExit = false }`)
    /// leaves stopped.
    @Test func serverStopEndsTheHostWithExitStatusZero() async throws {
        let host = try HostUnderTest()
        defer { host.stop() }
        try await host.ready(1)
        let client = host.client()
        _ = try await client.create(LocalCreateRequest(arguments: ["/bin/cat"]))

        let agent = try await client.create(LocalCreateRequest(
            arguments: ["/bin/sh", "-c", "read x; exec \"$0\" server stop --yes --socket \"$1\"", HostUnderTest.cli, host.socket]))
        let agentStream = try await client.attach(agent.terminal.id, role: .controller, secret: nil)
        try await agentStream.send(.input(Data("\n".utf8)))
        let (refusal, last) = try await collect(agentStream) { frame, _ in isExit(frame) }
        #expect(refusal.contains("inside agent terminal \(agent.terminal.id) can't stop the server"), "\(refusal)")
        guard case .exited(let code, _) = last else { Issue.record("the agent's CLI didn't exit"); return }
        #expect(code == 1)
        await agentStream.close()
        #expect(try await client.serverStatus().pid == host.pid)

        let socket = host.socket
        let stop = try await withHangGuard(HostUnderTest.guardLimit, "belfry-beta server stop") {
            await BelfryCLI.run(["server", "stop", "--yes", "--socket", socket],
                                context: CLIContext(environment: [:], variant: .beta, stopper: SignalStopper()))
        }
        #expect(stop.exitCode == .ok, "\(stop.stderr)")
        #expect(stop.stdout == "stopped belfry-host-beta (pid \(host.pid)), ending 1 shell\n")
        try await host.exited()
        #expect(host.process.terminationReason == .exit && host.process.terminationStatus == 0)
        try await host.lines.wait("stopping line") { $0.contains { $0.contains("stopping, ending 1 shell") } }
    }
}

/// Issue 0229: the hand-off state's remembered create answers are an additive key, so images
/// before it and after it still hand off to each other.
@Suite struct HostHandoffStateCompatibilityTests {
    /// `HostHandoffState` as 0.3.0 and 0.4.0 wrote and read it.
    struct OlderState: Codable {
        var variant: String
        var hostPID: Int32
        var writtenAt: Date
        var handoffs: Int
        var shell: ShellProvider.HandoffState
        var webSessions: [String: Double]
        var webSetupCode: WebAuthenticator.SetupCodeHandoff?
        var instanceID: String?
        var instance: String?
    }

    func plist<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    var answer: CreatedTerminal {
        CreatedTerminal(terminal: TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24),
                        secrets: ProcessSecrets.generate())
    }

    /// Issue 0239: a pending start, as a hand-off carries it.
    var start: RememberedRunStart {
        RememberedRunStart(caller: "local:batty", requestID: "s1", age: 2, projectId: "0b6c1d5e-8f53-4a43-9a0e-2f1d7c5b9e10", runID: "r")
    }

    /// Issue 0251: a pending slot restart, carried apart from the starts.
    var restart: RememberedRunStart {
        RememberedRunStart(caller: "local:batty", requestID: "s1", age: 2, projectId: "0b6c1d5e-8f53-4a43-9a0e-2f1d7c5b9e10", runID: "r",
                           slot: "slot")
    }

    @Test func anOlderImagesStateWithoutAnswersIsAdopted() throws {
        let older = OlderState(variant: "beta", hostPID: 42, writtenAt: Date(), handoffs: 1,
                               shell: ShellProvider.HandoffState(exits: 0, terminals: []), webSessions: ["token": 30],
                               webSetupCode: nil, instanceID: "instance", instance: nil)
        let state = try PropertyListDecoder().decode(HostHandoffState.self, from: plist(older))
        #expect(state.createAnswers == nil && state.instanceID == "instance" && state.webSessions == ["token": 30])
        #expect(state.runStarts == nil)
    }

    @Test func anOlderImageReadsThisStateAndIgnoresTheAnswers() throws {
        let remembered = CreateOnce.Remembered(caller: "local:batty", requestID: "r1", age: 3, terminal: answer)
        let state = HostHandoffState(variant: "beta", hostPID: 42, writtenAt: Date(), handoffs: 2,
                                     shell: ShellProvider.HandoffState(exits: 0, terminals: []), webSessions: [:],
                                     instanceID: "instance", instance: "work",
                                     createAnswers: CreateAnswersHandoff(exportedAt: 12, api: nil, local: [remembered]),
                                     runStarts: RunStartsHandoff(exportedAt: 13, starts: [start], restarts: [restart]))
        let data = try plist(state)
        let older = try PropertyListDecoder().decode(OlderState.self, from: data)
        #expect(older.handoffs == 2 && older.instance == "work")
        let decoded = try PropertyListDecoder().decode(HostHandoffState.self, from: data)
        #expect(decoded.createAnswers?.local == [remembered] && decoded.createAnswers?.api == nil)
        #expect(decoded.createAnswers?.exportedAt == 12)
        #expect(decoded.runStarts?.starts == [start] && decoded.runStarts?.exportedAt == 13)
        #expect(decoded.runStarts?.restarts == [restart])
        // The envelope's format is unchanged, so a 0.3.0 or 0.4.0 candidate still passes the check.
        #expect(Handoff.formatVersion == 1)
    }

    @Test func theMonotonicClockAdvances() {
        let first = BelfryHost.monotonicSeconds()
        let second = BelfryHost.monotonicSeconds()
        #expect(first > 0 && second >= first)
    }
}
