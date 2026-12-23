// TerminalStatusFile.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// The running terminals, written where only the local user can read them, so tools on this Mac
/// (`scripts/install-agent.sh`) can see what a restart would end without asking the web listener,
/// which Tailscale Serve exposes to the tailnet. Holds ids, titles, commands, pids and start
/// times; never terminal input or output.
public struct TerminalStatusFile: Sendable {
    public struct Status: Codable, Sendable, Equatable {
        public struct Terminal: Codable, Sendable, Equatable {
            public var id: String
            public var title: String
            public var command: String?
            public var pid: Int32?
            /// Seconds since 1970, whole, so shell scripts can do arithmetic on it.
            public var startedAt: Int

            public init(id: String, title: String, command: String?, pid: Int32?, startedAt: Int) {
                self.id = id
                self.title = title
                self.command = command
                self.pid = pid
                self.startedAt = startedAt
            }
        }

        public var version: Int
        /// The process that wrote the file; a reader checks it is still alive.
        public var pid: Int32
        public var updatedAt: Int
        public var terminals: [Terminal]

        public init(version: Int, pid: Int32, updatedAt: Int, terminals: [Terminal]) {
            self.version = version
            self.pid = pid
            self.updatedAt = updatedAt
            self.terminals = terminals
        }
    }

    public static let version = 1

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public enum WriteError: Error, Equatable {
        case system(String, Int32)
    }

    /// Replaces the file with the running terminals among `terminals`. The new contents go to a
    /// temporary file created 0600 and are renamed into place, so a reader never sees a partial
    /// file and the file is never readable by anyone else, whatever the umask.
    public func write(_ terminals: [TerminalInfo], hostPID: Int32 = getpid(), now: Date = Date()) throws {
        let running = terminals.filter { $0.state == .running }.map {
            Status.Terminal(id: $0.id, title: $0.title, command: $0.command, pid: $0.pid,
                            startedAt: Int($0.createdAt.timeIntervalSince1970))
        }
        let status = Status(version: Self.version, pid: hostPID, updatedAt: Int(now.timeIntervalSince1970),
                            terminals: running)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(status)

        let directory = url.deletingLastPathComponent().path
        if mkdir(directory, 0o700) != 0, errno != EEXIST { throw WriteError.system("mkdir", errno) }
        let temporary = directory + "/.\(url.lastPathComponent).\(getpid()).tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw WriteError.system("open", errno) }
        var failure: WriteError?
        if fchmod(fd, 0o600) != 0 { failure = .system("fchmod", errno) }
        if failure == nil {
            let written = data.withUnsafeBytes { SystemCall.write(fd, $0.baseAddress, $0.count) }
            if written != data.count { failure = .system("write", errno) }
        }
        close(fd)
        if failure == nil, rename(temporary, url.path) != 0 { failure = .system("rename", errno) }
        if let failure {
            unlink(temporary)
            throw failure
        }
    }

    public func read() throws -> Status {
        try JSONDecoder().decodeUntrusted(Status.self, from: Data(contentsOf: url))
    }

    public func remove() {
        unlink(url.path)
    }
}
