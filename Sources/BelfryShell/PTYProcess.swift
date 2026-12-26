// PTYProcess.swift

import BelfryProtocol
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

/// One spawned process on a PTY. Every use of the master fd and the pid runs on one serial
/// queue, so nothing touches the fd after it is closed or signals a pid after it is reaped.
final class PTYProcess: @unchecked Sendable {
    enum Event: Sendable {
        case output(Data)
        /// The exit code (128 + N for signal N, as shells report it), and the signal when one ended it.
        case exited(Int32, signal: Int32?)
        /// After `pause()`: every event before it has been delivered and no other follows until
        /// `resume()`.
        case paused
    }

    /// How much output may wait to be `consumed` before the PTY is no longer read, so a program
    /// that prints faster than its output is handled blocks on its writes instead.
    static let outputWindow = 1 << 20

    let pid: pid_t
    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let master: Int32
    /// The exit watch for `pid` (a kqueue holding `NOTE_EXIT`, or a pidfd), armed before the child could run; -1 for an
    /// adopted child that had already exited.
    private let exitQueue: Int32
    /// An adopted child's wait status, when it had already exited by adoption.
    private let adoptedStatus: Int32?
    /// False for a shell taken back from a hand-off keeper (issue 0237): its parent died, so
    /// launchd or init reaps it and its exit status never reaches this process.
    let isChild: Bool
    private var paused = false
    /// Output yielded and not yet `consumed`; reading stops at `outputWindow` (issue 0210).
    private var unconsumed = 0
    private var held = false
    private var readSuspended = false
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private let queue = DispatchQueue(label: "Belfry.PTYProcess")
    private let sources = DispatchGroup()
    private var readSource: (any DispatchSourceRead)?
    private var writeSource: (any DispatchSourceWrite)?
    private var exitSource: (any DispatchSourceRead)?
    private var pending = Data()
    /// Bytes given to `write` and not yet written or dropped, readable from any thread.
    private let unwritten = Atomic<Int>(0)
    /// Bytes ever queued and ever written, and the callbacks waiting for a byte count.
    private var queuedTotal: UInt64 = 0
    private var writtenTotal: UInt64 = 0
    private var writeWaiters: [(UInt64, InputMark?, @Sendable () -> Void)] = []
    private var finished = false
    /// Set by `finish`; reported once the master and the exit watch are closed.
    private var exitCode: Int32?
    private var exitSignal: Int32?

    enum SpawnError: Error {
        case failed(Int32)
    }

    enum AdoptError: Error, Equatable {
        /// The fd isn't an open terminal.
        case badMaster
        /// The pid isn't this process's child (or was already reaped).
        case notAChild
        /// Its exit can't be watched; an errno.
        case watch(Int32)
        /// Not a child: the pid isn't (or can't be shown to be) the leader of the PTY's session.
        case notItsSession(Int32)
    }

    /// The wait status reported for a process that isn't this one's child when it ends: its real
    /// status went to launchd or init. Exit code 129, as for the SIGHUP a lost terminal gets.
    static let unknownStatus: Int32 = 129 << 8

    init(path: String, arguments: [String], environment: [String], workingDirectory: String,
         grid: TerminalGrid) throws(SpawnError) {
        var master: Int32 = -1
        var pid: pid_t = 0
        var exitQueue: Int32 = -1
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let result = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer in
                belfry_pty_spawn(path, argvBuffer.baseAddress, envpBuffer.baseAddress, workingDirectory,
                                 grid.columns, grid.rows, grid.pixelWidth, grid.pixelHeight, &master, &pid, &exitQueue)
            }
        }
        guard result == 0 else { throw .failed(result) }
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        self.master = master
        self.pid = pid
        self.exitQueue = exitQueue
        adoptedStatus = nil
        isChild = true
        (events, continuation) = AsyncStream.makeStream()
        queue.async { self.start() }
    }

    /// Takes over a child this process already has, on its PTY master: one inherited across an
    /// exec hand-off. The exit watch is registered before the non-blocking wait, so an exit is
    /// never missed; a child that exited during the hand-off reports its real status.
    init(adopting master: Int32, pid: pid_t) throws(AdoptError) {
        guard fcntl(master, F_GETFD) >= 0, isatty(master) == 1 else { throw .badMaster }
        var exitQueue: Int32 = -1
        let watch = belfry_pty_watch_exit(pid, &exitQueue)
        var status: Int32 = 0
        var waited: pid_t
        repeat {
            waited = waitpid(pid, &status, WNOHANG)
        } while waited < 0 && errno == EINTR
        if waited < 0 {
            if exitQueue >= 0 { close(exitQueue) }
            throw .notAChild
        }
        if waited == 0, watch != 0 { throw .watch(watch) }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        self.master = master
        self.pid = pid
        if waited == pid, exitQueue >= 0 {
            close(exitQueue)
            exitQueue = -1
        }
        self.exitQueue = exitQueue
        adoptedStatus = waited == pid ? status : nil
        isChild = true
        (events, continuation) = AsyncStream.makeStream()
        queue.async { self.start() }
    }

    /// Takes over a shell that isn't this process's child, on its PTY master: one a hand-off
    /// keeper held after the host that spawned it died (issue 0237). The exit watch (a kqueue's
    /// `NOTE_EXIT` or a pidfd, both fine on a non-child of the same user) is armed first, then the
    /// pid is checked to lead the PTY's session, so a pid that was reused is never signalled. One
    /// that has already exited is reported at once with `unknownStatus`, as is any later exit.
    init(adoptingNonChild master: Int32, pid: pid_t) throws(AdoptError) {
        guard fcntl(master, F_GETFD) >= 0, isatty(master) == 1 else { throw .badMaster }
        var exitQueue: Int32 = -1
        let watch = belfry_pty_watch_exit(pid, &exitQueue)
        if watch != 0, watch != ESRCH { throw .watch(watch) }
        if watch == 0 {
            let leader = belfry_pty_session_leader(master, pid)
            if leader != 0, leader != ESRCH {
                close(exitQueue)
                throw .notItsSession(leader)
            }
        }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        self.master = master
        self.pid = pid
        self.exitQueue = watch == 0 ? exitQueue : -1
        adoptedStatus = watch == 0 ? nil : Self.unknownStatus
        isChild = false
        (events, continuation) = AsyncStream.makeStream()
        queue.async { self.start() }
    }

    /// The PTY master, for a hand-off; valid only while the process runs and is paused.
    var masterDescriptor: Int32 { master }

    /// Stops reading output and watching for exit, then delivers `.paused`. Nothing is lost:
    /// unread output stays in the PTY and an exit stays to be reaped (by the next image, after a
    /// hand-off).
    func pause() {
        queue.async {
            if !self.paused, !self.finished {
                self.paused = true
                self.updateReading()
                self.writeSource?.suspend()
                self.exitSource?.suspend()
            }
            self.continuation.yield(.paused)
        }
    }

    /// Undoes `pause()`, when a hand-off didn't happen.
    func resume() {
        queue.async {
            guard self.paused else { return }
            self.paused = false
            self.updateReading()
            self.writeSource?.resume()
            self.exitSource?.resume()
            if !self.finished { self.flush() }
        }
    }

    /// A `sequencedInput` frame's client and seq, kept with its bytes while they wait, so a
    /// hand-off can say which frames are still to be written (issue 0192).
    struct InputMark: Sendable, Equatable {
        var client: String
        var seq: UInt64
    }

    /// Queues `data` for the PTY; `onWritten` runs on the process queue once all of it has been
    /// written to the master, and never if the process ends first. While paused it is only queued.
    func write(_ data: Data, mark: InputMark? = nil, onWritten: (@Sendable () -> Void)? = nil) {
        unwritten.add(data.count, ordering: .relaxed)
        queue.async {
            guard !self.finished else {
                self.unwritten.subtract(data.count, ordering: .relaxed)
                return
            }
            self.pending.append(data)
            self.queuedTotal += UInt64(data.count)
            if let onWritten { self.writeWaiters.append((self.queuedTotal, mark, onWritten)) }
            if !self.paused { self.flush() }
        }
    }

    /// Bytes given to `write` that haven't reached the PTY yet.
    var unwrittenCount: Int { unwritten.load(ordering: .relaxed) }

    /// After `pause()`: the input queued and not yet written, in order, for a hand-off, with the
    /// marks of the frames in it and where each one's bytes end. It stays queued, to be written
    /// if the hand-off doesn't happen.
    func unwrittenInput() async -> (bytes: Data, marks: [(end: Int, mark: InputMark)]) {
        await withCheckedContinuation { continuation in
            queue.async {
                let marks = self.writeWaiters.compactMap { target, mark, _ in
                    mark.map { (end: Int(target - self.writtenTotal), mark: $0) }
                }
                continuation.resume(returning: (self.pending, marks))
            }
        }
    }

    /// The consumer of `events` has handled `count` bytes of `.output`; reading resumes once at
    /// most half of `outputWindow` is waiting.
    func consumed(_ count: Int) {
        queue.async {
            self.unconsumed -= count
            guard self.held, self.unconsumed <= Self.outputWindow / 2 else { return }
            self.held = false
            self.updateReading()
        }
    }

    /// Returns once reading has stopped for want of `consumed` calls.
    func waitUntilHeld() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.held { continuation.resume() } else { self.heldWaiters.append(continuation) }
            }
        }
    }

    func resize(_ grid: TerminalGrid) {
        queue.async {
            guard !self.finished else { return }
            _ = belfry_pty_set_size(self.master, grid.columns, grid.rows, grid.pixelWidth, grid.pixelHeight)
        }
    }

    /// Signals the process group, then the process; a no-op once it has been reaped.
    func signal(_ signal: Int32) {
        queue.async {
            guard !self.finished else { return }
            _ = kill(-self.pid, signal)
            _ = kill(self.pid, signal)
        }
    }

    /// Whether the process's own group is the PTY's foreground group now: a shell at its prompt,
    /// not a program it runs (issue 0242). False once it has ended.
    func leadsForeground() -> Bool {
        queue.sync { !finished && ForegroundProcess.group(ofTerminal: master) == pid }
    }

    /// Runs `sampler` on the master; nil once the process has ended (and the master may be closed).
    func sample(with sampler: any TerminalProcessSampler) async -> TerminalProcessSample? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.finished ? nil : sampler.sample(master: self.master, shell: self.pid))
            }
        }
    }

    // MARK: - Queue only

    private func start() {
        let read = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        read.setEventHandler { [weak self] in _ = self?.drain() }
        track(read)
        readSource = read
        read.resume()

        if exitQueue >= 0 {
            let exit = DispatchSource.makeReadSource(fileDescriptor: exitQueue, queue: queue)
            exit.setEventHandler { [weak self] in self?.exitEvent() }
            track(exit)
            exitSource = exit
            exit.resume()
        }
        // The exit is reported and the stream ends only once both fds are closed, so whoever sees
        // the exit sees a process that holds nothing of the terminal any more.
        sources.notify(queue: queue) { [weak self, master, exitQueue, continuation] in
            close(master)
            if exitQueue >= 0 { close(exitQueue) }
            if let code = self?.exitCode { continuation.yield(.exited(code, signal: self?.exitSignal)) }
            continuation.finish()
        }
        if let adoptedStatus { finish(adoptedStatus) }
    }

    private func exitEvent() {
        guard belfry_exit_watch_fired(exitQueue) == 1 else { return }
        reap()
    }

    private func track(_ source: any DispatchSourceProtocol) {
        sources.enter()
        source.setCancelHandler { [sources] in sources.leave() }
    }

    /// Reads until the master would block, or, unless `all`, until `outputWindow` is waiting.
    /// Returns true at end of file (the slave side closed).
    private func drain(all: Bool = false) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while all || unconsumed < Self.outputWindow {
            let count = SystemCall.read(master, &buffer, buffer.count)
            if count > 0 {
                unconsumed += count
                continuation.yield(.output(Data(buffer[0..<count])))
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return false }
            cancelReading()
            return true
        }
        held = true
        updateReading()
        for waiter in heldWaiters { waiter.resume() }
        heldWaiters.removeAll()
        return false
    }

    /// Suspends or resumes the read source to match `paused` and `held`.
    private func updateReading() {
        guard let readSource else { return }
        let suspend = paused || held
        guard suspend != readSuspended else { return }
        readSuspended = suspend
        if suspend { readSource.suspend() } else { readSource.resume() }
    }

    /// A suspended source never runs its cancel handler, so it is resumed first.
    private func cancelReading() {
        if readSuspended { readSource?.resume() }
        readSuspended = false
        readSource?.cancel()
        readSource = nil
    }

    private func flush() {
        while !pending.isEmpty {
            let count = pending.withUnsafeBytes { SystemCall.write(master, $0.baseAddress, $0.count) }
            if count > 0 {
                pending.removeFirst(count)
                unwritten.subtract(count, ordering: .relaxed)
                writtenTotal += UInt64(count)
                notifyWritten()
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN {
                if writeSource == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
                    source.setEventHandler { [weak self] in self?.flush() }
                    track(source)
                    writeSource = source
                    source.resume()
                }
                return
            }
            unwritten.subtract(pending.count, ordering: .relaxed)
            pending.removeAll()
            writeWaiters.removeAll()
        }
        notifyWritten()
        writeSource?.cancel()
        writeSource = nil
    }

    private func notifyWritten() {
        while let (target, _, callback) = writeWaiters.first, target <= writtenTotal {
            writeWaiters.removeFirst()
            callback()
        }
    }

    /// After the exit watch fires: the child is exiting, so a blocking wait is brief.
    private func reap() {
        guard !finished else { return }
        guard isChild else { return finish(Self.unknownStatus) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { status = 0; break }
        }
        finish(status)
    }

    private func finish(_ status: Int32) {
        guard !finished else { return }
        _ = drain(all: true)
        finished = true
        unwritten.subtract(pending.count, ordering: .relaxed)
        pending.removeAll()
        writeWaiters.removeAll()
        cancelReading()
        writeSource?.cancel()
        exitSource?.cancel()
        writeSource = nil
        exitSource = nil
        exitCode = Self.exitCode(status)
        let signal = status & 0x7f
        exitSignal = signal == 0 ? nil : signal
    }

    private static func exitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}
