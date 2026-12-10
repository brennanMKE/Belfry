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

/// Reads the processes running as the server's user, in-process and without spawning (no `ps`).
/// The macOS reader is `DarwinProcessReader`; a Linux one (`/proc`, PSS from `smaps_rollup`) comes
/// later. Never reads command lines or environments.
public protocol ProcessReader: Sendable {
    /// The `ProcessesService.Group`s this reader fills.
    var groups: [String] { get }
    /// The user's processes with the lowest `limit` pids, ascending. Throws when the process table
    /// can't be listed at all.
    func read(limit: Int) throws -> ProcessTableReading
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
