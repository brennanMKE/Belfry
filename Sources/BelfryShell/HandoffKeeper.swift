// HandoffKeeper.swift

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

/// A hand-off keeper (issue 0237): a small process the host forks just before a hand-off's exec,
/// holding dups of every PTY master and of the state file, so that a new image that crashes,
/// exits or hangs before it serves doesn't take the terminals with it. The new image releases it
/// once it serves; if the host process dies first, the next belfry-host start of the instance
/// takes the fds back from it over its socket (`take(from:)`) and adopts them as after a hand-off.
/// The keeper is `belfry_keeper_spawn` in BelfryPTYShim: a fork of the old image, so it needs no
/// binary on disk (an update has already replaced it) and runs only async-signal-safe C.
public struct HandoffKeeper: Sendable, Equatable {
    /// The release channel: the host's end of a socket pair, or a taker's connection.
    public let channel: Int32
    public let pid: Int32

    public init(channel: Int32, pid: Int32) {
        self.channel = channel
        self.pid = pid
    }

    /// How long a keeper whose host died waits for a belfry-host to take the terminals.
    public static let orphanTimeout = Duration.seconds(600)
    /// When a keeper whose host lives but hasn't served says so on stderr (it keeps holding).
    public static let serveWarning = Duration.seconds(120)
    /// Test overrides of the two, in milliseconds, read by the host that forks the keeper.
    public static let orphanTimeoutVariable = "BELFRY_HANDOFF_KEEPER_ORPHAN_MS"
    public static let serveWarningVariable = "BELFRY_HANDOFF_KEEPER_SERVE_WARNING_MS"

    static let socketPrefix = "keeper."
    static let socketSuffix = ".sock"
    private static var logger: Logger { BelfryLogging.logger("Handoff") }

    /// `<channel>:<pid>`, the value of `Handoff.keeperFlag`.
    public var argument: String { "\(channel):\(pid)" }

    public static func parse(_ text: String) -> HandoffKeeper? {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let channel = Int32(parts[0]), channel > 2, let pid = Int32(parts[1]), pid > 1 else { return nil }
        return HandoffKeeper(channel: channel, pid: pid)
    }

    /// `<data>/run`, where keeper sockets go: made 0700 if missing (and `create`); nil unless it is a folder of
    /// this user's that nobody else can enter.
    public static func folder(data: URL, create: Bool = true) -> URL? {
        let folder = data.appendingPathComponent("run")
        if create, mkdir(folder.path, 0o700) != 0, errno != EEXIST { return nil }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else { return nil }
        return folder
    }

    /// Forks a keeper holding `state` and `masters` (they stay open here too), with its socket in
    /// `folder`. The channel is close-on-exec; clear it for the image that is to release it.
    public static func spawn(state: Int32, masters: [Int32], in folder: URL,
                             environment: [String: String] = ProcessInfo.processInfo.environment) throws(Handoff.Failure) -> HandoffKeeper {
        let fds = [state] + masters
        let orphan = milliseconds(environment[orphanTimeoutVariable], default: orphanTimeout)
        let warning = milliseconds(environment[serveWarningVariable], default: serveWarning)
        var channel: Int32 = -1
        var pid: pid_t = 0
        let result = fds.withUnsafeBufferPointer { buffer in
            belfry_keeper_spawn(buffer.baseAddress, Int32(buffer.count), folder.path, orphan, warning, &channel, &pid)
        }
        guard result == 0 else { throw .system("belfry_keeper_spawn", result) }
        return HandoffKeeper(channel: channel, pid: pid)
    }

    /// For an image started with `--adopt-fd` and no keeper (the image that exec'd it predates
    /// keepers): forks one for itself, holding the state file and the masters its header lists,
    /// before anything else can fail. It covers all but the first moments after the exec, which
    /// the candidate check already ran through. Nil (logged) when it can't.
    public static func spawnForAdoption(stateFD: Int32, data: URL) -> HandoffKeeper? {
        guard let orphans = Handoff.peekOrphans(fd: stateFD) else { return nil }
        let masters = orphans.map(\.masterFD).filter { $0 > 2 && fcntl($0, F_GETFD) >= 0 && isatty($0) == 1 }
        guard let folder = folder(data: data) else {
            logger.error("no hand-off keeper: \(data.path, privacy: .public)/run isn't a private folder of this user's")
            return nil
        }
        do {
            let keeper = try spawn(state: stateFD, masters: masters, in: folder)
            logger.notice("hand-off keeper \(keeper.pid, privacy: .public) holds \(masters.count, privacy: .public) terminals until this image serves")
            return keeper
        } catch {
            logger.error("no hand-off keeper: \(error.description, privacy: .public)")
            return nil
        }
    }

    private static func milliseconds(_ text: String?, default value: Duration) -> UInt32 {
        if let text, let parsed = UInt32(text) { return parsed }
        return milliseconds(value)
    }

    private static func milliseconds(_ value: Duration) -> UInt32 {
        UInt32(clamping: value.components.seconds * 1000 + value.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Lets the keeper go and waits, up to `timeout`, until it holds nothing. Closes the channel.
    /// Returns 0 or an errno.
    @discardableResult
    public func release(timeout: Duration = .seconds(5)) -> Int32 {
        belfry_keeper_release(channel, Self.milliseconds(timeout))
    }

    /// What a keeper whose host died gave back.
    public struct Taken: Sendable {
        /// The keeper, with the connection to release once every terminal is served.
        public let keeper: HandoffKeeper
        /// The host that died: the state's `hostPID`.
        public let hostPID: Int32
        /// The state file, at offset 0.
        public let stateFD: Int32
        /// Each PTY master by the number it had in the dead host.
        public let masters: [Int32: Int32]

        /// Closes what wasn't adopted: masters not in `adopted`, which the state named nowhere.
        public func closeMasters(except adopted: Set<Int32>) {
            for fd in masters.values where !adopted.contains(fd) { close(fd) }
        }
    }

    /// The pids of the keepers in `folder` that still run (issue 0255), without asking them anything.
    public static func running(in folder: URL) -> [Int32] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.compactMap { name -> Int32? in
            guard name.hasPrefix(socketPrefix), name.hasSuffix(socketSuffix),
                  let pid = Int32(name.dropFirst(socketPrefix.count).dropLast(socketSuffix.count)), pid > 1,
                  kill(pid, 0) == 0 else { return nil }
            return pid
        }.sorted()
    }

    /// Takes the terminals from a keeper in `folder` whose host died, if there is one. A socket
    /// nobody listens on is removed; one whose keeper still serves a live host (it doesn't answer
    /// within `timeout`) is left alone. `notes` says what was found, for the log.
    public static func take(from folder: URL, timeout: Duration = .seconds(5)) -> (taken: Taken?, notes: [String]) {
        var notes: [String] = []
        defer { for note in notes { logger.notice("\(note, privacy: .public)") } }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let candidates = names.compactMap { name -> (String, Int32)? in
            guard name.hasPrefix(socketPrefix), name.hasSuffix(socketSuffix),
                  let pid = Int32(name.dropFirst(socketPrefix.count).dropLast(socketSuffix.count)), pid > 1 else { return nil }
            return (folder.appendingPathComponent(name).path, pid)
        }.sorted { $0.1 < $1.1 }
        let limit = milliseconds(timeout)
        for (path, pid) in candidates {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else {
                notes.append("\(path) isn't a socket of this user's; left alone")
                continue
            }
            var fds = [Int32](repeating: -1, count: Int(BELFRY_KEEPER_MAX_FDS))
            var numbers = [Int32](repeating: -1, count: Int(BELFRY_KEEPER_MAX_FDS))
            var count: Int32 = 0
            var host: pid_t = 0
            var connection: Int32 = -1
            let result = fds.withUnsafeMutableBufferPointer { fdBuffer in
                numbers.withUnsafeMutableBufferPointer { numberBuffer in
                    belfry_keeper_take(path, pid, limit, fdBuffer.baseAddress, numberBuffer.baseAddress, Int32(fdBuffer.count),
                                       &count, &host, &connection)
                }
            }
            switch result {
            case 0:
                let stateFD = fds[0]
                guard lseek(stateFD, 0, SEEK_SET) == 0 else {
                    notes.append("keeper \(pid): its state file can't be read: \(String(cString: strerror(errno)))")
                    for fd in fds.prefix(Int(count)) { close(fd) }
                    close(connection)
                    continue
                }
                var masters: [Int32: Int32] = [:]
                for index in 1..<Int(count) {
                    if masters[numbers[index]] != nil { close(fds[index]) } else { masters[numbers[index]] = fds[index] }
                }
                notes.append("took \(masters.count) terminals from hand-off keeper \(pid) (host pid \(host) ended before it served)")
                return (Taken(keeper: HandoffKeeper(channel: connection, pid: pid), hostPID: host, stateFD: stateFD, masters: masters), notes)
            case ECONNREFUSED, ENOENT:
                unlink(path)
                notes.append("removed \(path): no keeper listens on it")
            case EBUSY:
                notes.append("hand-off keeper \(pid) didn't answer: its host still runs")
            default:
                notes.append("hand-off keeper \(pid) at \(path): \(String(cString: strerror(result)))")
            }
        }
        return (nil, notes)
    }
}
