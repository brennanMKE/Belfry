// ProcessReader.swift

import BelfryProtocol
import Foundation
import Synchronization

/// One process as a `ProcessReader` reads it: cumulative CPU time rather than a percent.
public struct ProcessReading: Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var path: String?
    public var startedAt: Date
    /// User plus system CPU time since the process started; nil when it can't be read.
    public var cpuNanoseconds: UInt64?
    public var memoryBytes: DataBytes?

    public init(pid: Int32, name: String, path: String? = nil, startedAt: Date, cpuNanoseconds: UInt64? = nil,
                memoryBytes: DataBytes? = nil) {
        self.pid = pid
        self.name = name
        self.path = path
        self.startedAt = startedAt
        self.cpuNanoseconds = cpuNanoseconds
        self.memoryBytes = memoryBytes
    }
}

/// The server user's processes at one moment.
public struct ProcessTableReading: Sendable, Equatable {
    /// A monotonic clock that stops when the machine sleeps, as CPU time does.
    public var uptimeNanoseconds: UInt64
    /// By pid, at most the limit asked for.
    public var processes: [ProcessReading]
    /// Every process of the user, including those past the limit.
    public var totalCount: Int

    public init(uptimeNanoseconds: UInt64, processes: [ProcessReading], totalCount: Int) {
        self.uptimeNanoseconds = uptimeNanoseconds
        self.processes = processes
        self.totalCount = totalCount
    }
}

/// Reads the processes running as the server's user, in-process and without spawning (no `ps`,
/// no `lsof`). The macOS reader is `DarwinProcessReader`; a Linux one (`/proc`, PSS from
/// `smaps_rollup`) comes later. Never reads an environment, and reads a command line only for one
/// process of the user (`inspect`), never in the list.
public protocol ProcessReader: Sendable {
    /// The `ProcessesService.Group`s this reader fills in a list.
    var groups: [String] { get }
    /// The `ProcessesService.Group`s this reader fills in a `ProcessDetailReading`.
    var detailGroups: [String] { get }
    /// What `ProcessDetailReading.memoryBytes` measures.
    var memoryMetric: ProcessMemoryMetric { get }
    /// The user's processes with the lowest `limit` pids, ascending. Throws when the process table
    /// can't be listed at all.
    func read(limit: Int) throws -> ProcessTableReading
    /// Every process of the user, by pid, with only what names and relates it: cheap enough to
    /// resolve a name or find children.
    func identities() throws -> [ProcessIdentity]
    /// One process. `permissionDenied` for another user's process, read no further.
    func inspect(_ pid: Int32) -> ProcessLookup<ProcessDetailReading>
    /// One process's open descriptors, the lowest `limit` of them.
    func openFiles(of pid: Int32, limit: Int) -> ProcessLookup<ProcessOpenFiles>
}

/// A read of one process by pid.
public enum ProcessLookup<Value: Sendable & Equatable>: Sendable, Equatable {
    case found(Value)
    /// It belongs to another user.
    case permissionDenied
    /// No such process, or a zombie.
    case notFound
}

/// Who a process is, and its parent.
public struct ProcessIdentity: Sendable, Equatable {
    public var pid: Int32
    public var parentPid: Int32
    public var name: String
    public var startedAt: Date

    public init(pid: Int32, parentPid: Int32, name: String, startedAt: Date) {
        self.pid = pid
        self.parentPid = parentPid
        self.name = name
        self.startedAt = startedAt
    }

    /// The process a `name` target follows among `identities`: the longest-running one with that
    /// name, then the lowest pid.
    public static func longestRunning(named name: String, in identities: [ProcessIdentity]) -> ProcessIdentity? {
        identities.filter { $0.name == name }.min { ($0.startedAt, $0.pid) < ($1.startedAt, $1.pid) }
    }

    /// `pid`'s immediate children among `identities`, by pid, at most `limit`.
    public static func children(of pid: Int32, in identities: [ProcessIdentity],
                                limit: Int = ProcessesService.maxChildren) -> ProcessChildren {
        let children = identities.filter { $0.parentPid == pid && $0.pid != pid }.sorted { $0.pid < $1.pid }
        return ProcessChildren(children: children.prefix(limit).map { ProcessChild(pid: $0.pid, name: $0.name, startedAt: $0.startedAt) },
                               totalCount: children.count)
    }
}

/// One process of the user as `inspect` reads it, with cumulative CPU time.
public struct ProcessDetailReading: Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var path: String?
    public var startedAt: Date
    /// The same monotonic clock as `ProcessTableReading.uptimeNanoseconds`.
    public var uptimeNanoseconds: UInt64
    public var cpuNanoseconds: UInt64?
    public var memoryBytes: DataBytes?
    /// Already capped at `ProcessesService.maxCommandLineBytes`.
    public var commandLine: String?
    public var commandLineTruncated: Bool
    public var residentBytes: DataBytes?
    public var threadCount: Int?
    public var openFileCount: Int?
    public var workingDirectory: String?

    public init(pid: Int32, name: String, path: String? = nil, startedAt: Date, uptimeNanoseconds: UInt64,
                cpuNanoseconds: UInt64? = nil, memoryBytes: DataBytes? = nil, commandLine: String? = nil,
                commandLineTruncated: Bool = false, residentBytes: DataBytes? = nil, threadCount: Int? = nil,
                openFileCount: Int? = nil, workingDirectory: String? = nil) {
        self.pid = pid
        self.name = name
        self.path = path
        self.startedAt = startedAt
        self.uptimeNanoseconds = uptimeNanoseconds
        self.cpuNanoseconds = cpuNanoseconds
        self.memoryBytes = memoryBytes
        self.commandLine = commandLine
        self.commandLineTruncated = commandLineTruncated
        self.residentBytes = residentBytes
        self.threadCount = threadCount
        self.openFileCount = openFileCount
        self.workingDirectory = workingDirectory
    }

    /// `arguments` joined with spaces, cut to at most `maxBytes` UTF-8 bytes on a character boundary.
    public static func commandLine(_ arguments: [String], maxBytes: Int = ProcessesService.maxCommandLineBytes)
        -> (commandLine: String, truncated: Bool) {
        let full = arguments.joined(separator: " ")
        guard full.utf8.count > maxBytes else { return (full, false) }
        var cut = ""
        var bytes = 0
        for character in full {
            let size = character.utf8.count
            guard bytes + size <= maxBytes else { break }
            cut.append(character)
            bytes += size
        }
        return (cut, true)
    }
}

public struct ProcessReaderError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The call that failed (`proc_listallpids`); never a path, name or pid.
    public var call: String
    public var code: Int32

    public init(call: String, code: Int32) {
        self.call = call
        self.code = code
    }

    public var description: String { "\(call) failed (\(code))" }
}

/// Turns readings into `processes/1` list snapshots, computing each process's CPU percent from the
/// change in its CPU time since the previous reading. The baseline lives as long as the meter, so
/// a paused or re-opened subscription still has CPU on its next snapshot.
public final class ProcessMeter: Sendable {
    private struct Baseline {
        var uptimeNanoseconds: UInt64
        /// By pid; the start time tells a reused pid from the process that had it.
        var processes: [Int32: (startedAt: Date, cpuNanoseconds: UInt64)]
    }

    private let reader: any ProcessReader
    private let limit: Int
    private let baseline = Mutex<Baseline?>(nil)

    public init(reader: any ProcessReader, limit: Int = ProcessesService.maxListCount) {
        self.reader = reader
        self.limit = limit
    }

    public var groups: [String] { reader.groups }

    public func sample(at date: Date) throws -> ProcessListSnapshot {
        snapshot(try reader.read(limit: limit), at: date)
    }

    func snapshot(_ reading: ProcessTableReading, at date: Date) -> ProcessListSnapshot {
        let processes = Array(reading.processes.sorted { $0.pid < $1.pid }.prefix(limit))
        var next = Baseline(uptimeNanoseconds: reading.uptimeNanoseconds, processes: [:])
        for process in processes {
            if let cpu = process.cpuNanoseconds { next.processes[process.pid] = (process.startedAt, cpu) }
        }
        let previous = baseline.withLock { stored in
            defer { stored = next }
            return stored
        }
        let elapsed: UInt64? = previous.flatMap { previous in
            reading.uptimeNanoseconds > previous.uptimeNanoseconds ? reading.uptimeNanoseconds - previous.uptimeNanoseconds : nil
        }
        let rows = processes.map { process in
            var cpuPercent: ProcessCPUPercent?
            if let elapsed, let cpu = process.cpuNanoseconds, let before = previous?.processes[process.pid],
               before.startedAt == process.startedAt, cpu >= before.cpuNanoseconds {
                cpuPercent = (Double(cpu - before.cpuNanoseconds) / Double(elapsed) * 1000).rounded() / 10
            }
            return ProcessListRow(pid: process.pid, name: process.name, path: process.path, cpuPercent: cpuPercent,
                                  memoryBytes: process.memoryBytes, startedAt: process.startedAt)
        }
        return ProcessListSnapshot(processes: rows, totalCount: max(reading.totalCount, rows.count), sampledAt: date)
    }
}
