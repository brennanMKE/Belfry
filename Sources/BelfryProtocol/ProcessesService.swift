// ProcessesService.swift

import Foundation

/// `processes/1`: the server's process table.
///
/// Open `{service: "processes", version: 1, topic: "list", params: ProcessListParams}`; every
/// snapshot is a `ProcessListSnapshot` of the processes running as the server's user, in pid order,
/// at most `maxListCount`. There are no command lines, no sort and no limit: every subscriber of a
/// server shares one producer, and clients sort. Offered only to devices with controlOwn.
public enum ProcessesService {
    public static let version = 1
    public static let listTopic = "list"
    /// Seconds between snapshots when `ProcessListParams.interval` is absent.
    public static let defaultIntervalSeconds: Double = 1
    public static let intervalRange: ClosedRange<Double> = 1...60
    /// The most rows a list snapshot carries: the lowest pids win; `totalCount` says how many there were.
    public static let maxListCount = 4_000

    /// The optional row fields a server fills, sent in `DataOpened.groups`. A group missing there
    /// is absent from every row; a listed one may still be absent from a row it couldn't read.
    public enum Group {
        public static let path = "path"
        public static let cpu = "cpu"
        public static let memory = "memory"
    }
}

/// The params of a `processes/1` `list` subscription.
public struct ProcessListParams: Codable, Sendable, Equatable {
    /// Seconds between snapshots, 1 to 60; `ProcessesService.defaultIntervalSeconds` when absent.
    public var interval: Double?

    public init(interval: Double? = nil) {
        self.interval = interval
    }
}

/// One `processes/1` `list` snapshot.
public struct ProcessListSnapshot: Codable, Sendable, Equatable {
    /// By pid, ascending; at most `ProcessesService.maxListCount`.
    public var processes: [ProcessListRow]
    /// The server user's processes when sampled, including any past the cap.
    public var totalCount: Int
    public var sampledAt: Date

    public init(processes: [ProcessListRow], totalCount: Int, sampledAt: Date) {
        self.processes = processes
        self.totalCount = totalCount
        self.sampledAt = sampledAt
    }
}

/// One process in a list snapshot. A field the server couldn't read is absent.
public struct ProcessListRow: Codable, Sendable, Equatable {
    public var pid: Int32
    /// The kernel's short name, or the executable's file name.
    public var name: String
    /// The executable.
    public var path: String?
    /// Percent of one core over the time since the previous sample, so it may exceed 100. Absent
    /// the first time the server sees the process.
    public var cpuPercent: ProcessCPUPercent?
    /// macOS `phys_footprint`; Linux PSS later.
    public var memoryBytes: DataBytes?
    public var startedAt: Date

    public init(pid: Int32, name: String, path: String? = nil, cpuPercent: ProcessCPUPercent? = nil,
                memoryBytes: DataBytes? = nil, startedAt: Date) {
        self.pid = pid
        self.name = name
        self.path = path
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.startedAt = startedAt
    }
}
