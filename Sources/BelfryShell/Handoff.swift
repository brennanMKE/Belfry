// Handoff.swift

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
#if canImport(os)
import os
#endif

/// The pieces of an exec hand-off (issue 0025): the running host writes its state to an unlinked
/// file, keeps the PTY masters and that file open across `execv`, and becomes the new binary with
/// the same pid, so the shells stay its children.
public enum Handoff {
    /// The state format this build writes; a candidate binary must be able to read it.
    public static let formatVersion: UInt32 = 1
    /// The formats this build can adopt.
    public static let readableVersions: Set<UInt32> = [1]
    /// The host flag that adopts a hand-off: `--adopt-fd <fd>`.
    public static let adoptFlag = "--adopt-fd"
    /// The host flag a candidate answers before anything else: `--handoff-check <format>`.
    public static let checkFlag = "--handoff-check"

    /// A candidate's whole answer to `--handoff-check <format>` when it can adopt that format.
    public static func checkAnswer(variant: String) -> String {
        "belfry-host handoff-check ok variant=\(variant)"
    }

    /// The new image's flag for its keeper (issue 0237): `--handoff-keeper <channel fd>:<keeper pid>`.
    /// Passed only to a candidate that listed `keeperFeature`.
    public static let keeperFlag = "--handoff-keeper"
    /// Set (to anything) in the environment of `--handoff-check`, it asks the candidate to list
    /// what it supports after its answer, one `featureLine` each. An older candidate ignores it and
    /// answers as before; an older host never sets it, so its exact-match check still passes.
    public static let checkFeaturesVariable = "BELFRY_HANDOFF_CHECK_FEATURES"
    /// The candidate releases a hand-off keeper once it serves (`keeperFlag`).
    public static let keeperFeature = "keeper"
    /// The candidate adopts shells that aren't the host's children (ones taken back from a keeper).
    public static let adoptsNonChildrenFeature = "non-child"
    /// The features this build lists.
    public static let features: [String] = [keeperFeature, adoptsNonChildrenFeature]

    public static func featureLine(_ feature: String) -> String {
        "belfry-host handoff-check feature \(feature)"
    }

    private static let magic = Array("BELFRYHO".utf8)
    private static var logger: Logger { BelfryLogging.logger("Handoff") }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case system(String, Int32)
        case candidate(String)

        public var description: String {
            switch self {
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            case .candidate(let why): why
            }
        }
    }

    // MARK: - The state file

    /// Writes the envelope (magic, format, the orphans' pids and masters, then `payload`) to a
    /// 0600 file in `folder` that has no name (O_TMPFILE on Linux) or is unlinked at once, so its
    /// secrets never sit in a named file. Returns its fd at offset 0, close-on-exec; the caller
    /// clears that just before exec.
    public static func writeState(_ payload: Data, orphans: [HandoffOrphan], in folder: URL,
                                  version: UInt32 = formatVersion) throws(Failure) -> Int32 {
        let fd = try unnamedFile(in: folder)
        var bytes = magic
        append(version, to: &bytes)
        append(UInt32(orphans.count), to: &bytes)
        for orphan in orphans {
            append(UInt32(bitPattern: orphan.pid), to: &bytes)
            append(UInt32(bitPattern: orphan.masterFD), to: &bytes)
        }
        append(UInt64(payload.count), to: &bytes)
        guard fchmod(fd, 0o600) == 0 else { return try fail(fd, "fchmod") }
        // The payload is written from where it is: it holds every terminal's scrollback.
        guard bytes.withUnsafeBytes({ writeAll(fd, $0) }), payload.withUnsafeBytes({ writeAll(fd, $0) }) else {
            return try fail(fd, "write")
        }
        guard lseek(fd, 0, SEEK_SET) == 0 else { return try fail(fd, "lseek") }
        return fd
    }

    private static func writeAll(_ fd: Int32, _ buffer: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let written = SystemCall.write(fd, buffer.baseAddress.map { $0 + offset }, buffer.count - offset)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }

    /// A close-on-exec fd on a file in `folder` with no name left: O_TMPFILE where the system and
    /// filesystem have it, else a file made with a random name and unlinked at once.
    static func unnamedFile(in folder: URL) throws(Failure) -> Int32 {
        let unnamed = belfry_open_unnamed_file(folder.path)
        if unnamed >= 0 { return unnamed }
        var template = Array(folder.appendingPathComponent(".handoff.XXXXXX").path.utf8CString)
        #if canImport(Darwin)
        let fd = template.withUnsafeMutableBufferPointer { mkostemp($0.baseAddress!, O_CLOEXEC) }
        #else
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        if fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        #endif
        guard fd >= 0 else { throw .system("mkstemp", errno) }
        let path = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        unlink(path)
        return fd
    }

    private static func fail(_ fd: Int32, _ call: String) throws(Failure) -> Int32 {
        let code = errno
        close(fd)
        throw .system(call, code)
    }

    public enum ReadResult: Sendable, Equatable {
        /// A format this build reads, with its payload.
        case state(Data, orphans: [HandoffOrphan])
        /// Only the orphans could be read: an unknown format or a bad payload.
        case orphansOnly([HandoffOrphan], String)
        case unreadable(String)
    }

    /// Reads and closes the state file.
    public static func readState(fd: Int32) -> ReadResult {
        defer { close(fd) }
        var data = [UInt8]()
        var info = stat()
        if fstat(fd, &info) == 0, info.st_size > 0 { data.reserveCapacity(Int(info.st_size)) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = SystemCall.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count < 0 { return .unreadable("read failed: \(String(cString: strerror(errno)))") }
            if count == 0 { break }
            buffer.withUnsafeBufferPointer { data.append(contentsOf: $0.prefix(count)) }
        }
        var cursor = data[...]
        guard cursor.count >= magic.count, Array(cursor.prefix(magic.count)) == magic else { return .unreadable("not a hand-off file") }
        cursor = cursor.dropFirst(magic.count)
        guard let version = take32(&cursor), let count = take32(&cursor), count <= 1 << 16 else {
            return .unreadable("truncated hand-off file")
        }
        var orphans: [HandoffOrphan] = []
        for _ in 0..<count {
            guard let pid = take32(&cursor), let fd = take32(&cursor) else { return .unreadable("truncated hand-off file") }
            orphans.append(HandoffOrphan(pid: Int32(bitPattern: pid), masterFD: Int32(bitPattern: fd)))
        }
        guard readableVersions.contains(version) else { return .orphansOnly(orphans, "unknown hand-off format \(version)") }
        guard let high = take32(&cursor), let low = take32(&cursor) else { return .orphansOnly(orphans, "truncated hand-off file") }
        let length = UInt64(high) << 32 | UInt64(low)
        guard UInt64(cursor.count) == length else { return .orphansOnly(orphans, "truncated hand-off payload") }
        return .state(Data(cursor), orphans: orphans)
    }

    /// The orphans a state file lists, read without moving its offset (whatever its format), or
    /// nil when it isn't a hand-off file.
    public static func peekOrphans(fd: Int32) -> [HandoffOrphan]? {
        func read(_ count: Int, at offset: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            var done = 0
            while done < count {
                let got = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, off_t(offset + done)) }
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { return nil }
                done += got
            }
            return bytes
        }
        guard let head = read(magic.count + 8, at: 0), Array(head.prefix(magic.count)) == magic else { return nil }
        var cursor = head.dropFirst(magic.count)
        guard take32(&cursor) != nil, let count = take32(&cursor), count <= 1 << 16 else { return nil }
        guard let entries = read(Int(count) * 8, at: head.count) else { return count == 0 ? [] : nil }
        var rest = entries[...]
        var orphans: [HandoffOrphan] = []
        while let pid = take32(&rest), let master = take32(&rest) {
            orphans.append(HandoffOrphan(pid: Int32(bitPattern: pid), masterFD: Int32(bitPattern: master)))
        }
        return orphans
    }

    private static func append(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes += withUnsafeBytes(of: value.bigEndian, Array.init)
    }

    private static func append(_ value: UInt64, to bytes: inout [UInt8]) {
        bytes += withUnsafeBytes(of: value.bigEndian, Array.init)
    }

    private static func take32(_ cursor: inout ArraySlice<UInt8>) -> UInt32? {
        guard cursor.count >= 4 else { return nil }
        let value = cursor.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        cursor = cursor.dropFirst(4)
        return value
    }

    // MARK: - Descriptors

    /// This process's open fds.
    public static func openDescriptors() -> [Int32] {
        #if canImport(Darwin)
        let pid = getpid()
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let capacity = Int(size) / MemoryLayout<proc_fdinfo>.stride + 16
        var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let used = infos.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0 else { return [] }
        return infos.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride).map(\.proc_fd)
        #else
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
        // The listing's own fd is closed by now, so it drops out at the fcntl check.
        return names.compactMap { Int32($0) }.filter { fcntl($0, F_GETFD) >= 0 }.sorted()
        #endif
    }

    /// Marks every fd above stderr close-on-exec except `keep`, which lose it: after this, an
    /// exec carries exactly stdin, stdout, stderr and `keep`.
    public static func prepareDescriptors(keeping keep: Set<Int32>) {
        for fd in openDescriptors() where fd > 2 {
            let flags = fcntl(fd, F_GETFD)
            guard flags >= 0 else { continue }
            _ = fcntl(fd, F_SETFD, keep.contains(fd) ? flags & ~FD_CLOEXEC : flags | FD_CLOEXEC)
        }
    }

    /// Puts close-on-exec back on `fds`, after an exec that failed.
    public static func restoreCloseOnExec(_ fds: Set<Int32>) {
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    }

    // MARK: - Exec

    /// Becomes `executable` with `arguments` (argv[0] is `executable`) and this environment.
    /// Returns only when exec fails, with its errno.
    public static func exec(_ executable: String, arguments: [String]) -> Int32 {
        #if canImport(Darwin)
        fflush(stdout)
        fflush(stderr)
        #else
        fflush(nil)
        #endif
        var empty = sigset_t()
        sigemptyset(&empty)
        var previous = sigset_t()
        pthread_sigmask(SIG_SETMASK, &empty, &previous)
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        execv(executable, argv)
        let code = errno
        pthread_sigmask(SIG_SETMASK, &previous, nil)
        return code
    }

    // MARK: - The candidate check

    /// Runs `executable --handoff-check <format>` and succeeds only if it answers that it can
    /// adopt this build's format for `variant`. A binary that predates hand-off fails it (it
    /// rejects the flag), and so does any other. Returns the features it lists (none from a build
    /// before issue 0237).
    @discardableResult
    public static func checkCandidate(_ executable: String, variant: String,
                                      timeout: Duration = .seconds(10)) throws(Failure) -> Set<String> {
        guard executable.hasPrefix("/") else { throw .candidate("\(executable) is not an absolute path") }
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw .candidate("\(executable) is not an executable file")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [checkFlag, String(formatVersion)]
        var environment = ProcessInfo.processInfo.environment
        environment[checkFeaturesVariable] = "1"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw .candidate("can't run \(executable): \(error.localizedDescription)")
        }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        if exited.wait(timeout: .now() + seconds) == .timedOut {
            process.terminate()
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
            throw .candidate("\(executable) didn't answer the hand-off check")
        }
        let data = Self.readAvailable(output.fileHandleForReading.fileDescriptor)
        let lines = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard process.terminationReason == .exit, process.terminationStatus == 0, lines.first == checkAnswer(variant: variant) else {
            logger.notice("hand-off check refused by \(executable, privacy: .public): status \(process.terminationStatus, privacy: .public)")
            throw .candidate("\(executable) can't adopt this host's state (an older build, another variant or not belfry-host)")
        }
        let prefix = featureLine("")
        return Set(lines.dropFirst().filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
    }

    /// What is in the pipe now, without waiting for its end (a grandchild could hold it open).
    private static func readAvailable(_ fd: Int32) -> Data {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 1 << 16 {
            let count = SystemCall.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }
}
