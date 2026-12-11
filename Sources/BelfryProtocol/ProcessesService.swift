// ProcessesService.swift

import Foundation

/// `processes/1`: the server's process table, and one process followed over time.
///
/// - `list`: open `{service: "processes", version: 1, topic: "list", params: ProcessListParams}`;
///   every snapshot is a `ProcessListSnapshot` of the processes running as the server's user, in
///   pid order, at most `maxListCount`. There are no command lines, no sort and no limit: every
///   subscriber of a server shares one producer, and clients sort.
/// - `process`: open with `ProcessParams`; every snapshot is a `ProcessSnapshot` of the one
///   process the target resolves to, re-resolved each tick. A `pid` target may be pinned to a
///   start time (`ProcessParams.startedAt`) so a reused pid reads as `exited`. Requests `openFiles`
///   (`ProcessOpenFiles`) and `children` (`ProcessChildren`) on the subscription answer for the
///   process it holds.
///
/// Offered only to devices with controlOwn. Only processes of the server's user are read; another
/// user's process is reported by pid with `permissionDenied` and nothing else.
public enum ProcessesService {
    public static let version = 1
    public static let listTopic = "list"
    public static let processTopic = "process"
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
        /// `process` only: `ProcessDetail.commandLine`.
        public static let commandLine = "commandLine"
        /// `process` only: `ProcessDetail.residentBytes`.
        public static let resident = "resident"
        /// `process` only: `ProcessDetail.threadCount`.
        public static let threads = "threads"
        /// `process` only: `ProcessDetail.openFileCount` and the `openFiles` request.
        public static let openFiles = "openFiles"
        /// `process` only: `ProcessDetail.workingDirectory`. Advertised as
        /// `ServerCapability.processesWorkingDirectory`.
        public static let workingDirectory = "workingDirectory"
    }

    /// The requests on a `process` subscription.
    public enum Request {
        /// No params; answers `ProcessOpenFiles`.
        public static let openFiles = "openFiles"
        /// No params; answers `ProcessChildren`.
        public static let children = "children"
    }

    /// The longest `ProcessDetail.commandLine`, in UTF-8 bytes; a longer one is cut and
    /// `commandLineTruncated` set.
    public static let maxCommandLineBytes = 4_096
    /// The most entries an `openFiles` answer carries: the lowest descriptors win.
    public static let maxOpenFiles = 1_000
    /// The most entries a `children` answer carries: the lowest pids win.
    public static let maxChildren = 1_000
    /// The longest `ProcessTarget.name`, in UTF-8 bytes.
    public static let maxNameBytes = 256

    /// Whether two start times name the same process: equal to the whole second (UTC, rounded
    /// down). Dates travel as ISO 8601 without fractional seconds, which drops the sub-second part
    /// a server reads (microseconds on macOS), so a `startedAt` a server sent still matches the
    /// process after a JSON round trip. Two processes taking the same pid within one second is not
    /// a case this has to tell apart.
    public static func startTimesMatch(_ a: Date, _ b: Date) -> Bool {
        a.timeIntervalSince1970.rounded(.down) == b.timeIntervalSince1970.rounded(.down)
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

/// What a `process` subscription follows.
///
/// On the wire an object with exactly one key: `{"terminal": {"id": "..."}}`, `{"pid": 123}` or
/// `{"name": "zsh"}`.
public enum ProcessTarget: Codable, Sendable, Hashable {
    /// The foreground process group leader of a terminal this device may see, re-read every tick.
    /// The subscription ends `targetEnded` when the terminal exits or is forgotten.
    case terminal(id: String)
    /// One process; once it exits (or its pid is reused) the state stays `exited`.
    case pid(Int32)
    /// The longest-running process of the server's user with this name (the list's `name`,
    /// case-sensitive), then the next one when it exits; `waiting` while there is none.
    case name(String)

    private enum CodingKeys: String, CodingKey { case terminal, pid, name }
    private enum TerminalKeys: String, CodingKey { case id }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "a target has exactly one of terminal, pid, name"))
        }
        switch key {
        case .terminal:
            let terminal = try container.nestedContainer(keyedBy: TerminalKeys.self, forKey: .terminal)
            self = .terminal(id: try terminal.decode(String.self, forKey: .id))
        case .pid: self = .pid(try container.decode(Int32.self, forKey: .pid))
        case .name: self = .name(try container.decode(String.self, forKey: .name))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .terminal(let id):
            var terminal = container.nestedContainer(keyedBy: TerminalKeys.self, forKey: .terminal)
            try terminal.encode(id, forKey: .id)
        case .pid(let pid): try container.encode(pid, forKey: .pid)
        case .name(let name): try container.encode(name, forKey: .name)
        }
    }
}

/// The params of a `processes/1` `process` subscription.
public struct ProcessParams: Codable, Sendable, Equatable {
    public var target: ProcessTarget
    /// Seconds between snapshots, 1 to 60; `ProcessesService.defaultIntervalSeconds` when absent.
    public var interval: Double?
    /// `pid` targets only (`badParams` with another target): the start time of the process the
    /// client means, as a list row or snapshot sent it, compared with
    /// `ProcessesService.startTimesMatch`. When the pid has no process, another user's, or one
    /// that started at another time, the subscription opens and its first snapshot is already
    /// `exited`, with no `process`. Absent: the pid's current process is followed, and a pid with
    /// no process is refused `notFound`.
    public var startedAt: Date?

    public init(target: ProcessTarget, interval: Double? = nil, startedAt: Date? = nil) {
        self.target = target
        self.interval = interval
        self.startedAt = startedAt
    }
}

/// Where a followed process stands. Unknown values from a newer server decode as themselves.
public struct ProcessRunState: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// The target resolved to a process of the server's user and it was read.
    public static let running = ProcessRunState(rawValue: "running")
    /// A `pid` target's process is gone, or its pid now belongs to another process (including,
    /// from the first snapshot, a process other than the one `ProcessParams.startedAt` names).
    public static let exited = ProcessRunState(rawValue: "exited")
    /// A `terminal` target has no foreground process group, or its leader has gone.
    public static let noForeground = ProcessRunState(rawValue: "noForeground")
    /// The target resolved to another user's process (`sudo`, a root daemon): only its pid is sent.
    public static let permissionDenied = ProcessRunState(rawValue: "permissionDenied")
    /// A `name` target matches no running process yet.
    public static let waiting = ProcessRunState(rawValue: "waiting")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// What `memoryBytes` measures. Never RSS where something better exists.
public struct ProcessMemoryMetric: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// macOS `phys_footprint`.
    public static let physFootprint = ProcessMemoryMetric(rawValue: "physFootprint")
    /// Linux proportional set size (`smaps_rollup`).
    public static let pss = ProcessMemoryMetric(rawValue: "pss")
    /// Resident set size, a last resort.
    public static let rss = ProcessMemoryMetric(rawValue: "rss")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// One `processes/1` `process` snapshot.
public struct ProcessSnapshot: Codable, Sendable, Equatable {
    public var runState: ProcessRunState
    /// The pid the target resolved to: absent for `noForeground`, and for `waiting` before any
    /// match. With `permissionDenied` it is the only thing sent about the process.
    public var pid: Int32?
    /// The process: live while `running`; the last reading, kept, once `exited` or `waiting`;
    /// absent for `noForeground` and `permissionDenied`.
    public var process: ProcessDetail?
    /// When `process` was read.
    public var lastSeenAt: Date?
    public var sampledAt: Date

    public init(runState: ProcessRunState, pid: Int32? = nil, process: ProcessDetail? = nil, lastSeenAt: Date? = nil,
                sampledAt: Date) {
        self.runState = runState
        self.pid = pid
        self.process = process
        self.lastSeenAt = lastSeenAt
        self.sampledAt = sampledAt
    }
}

/// One process of the server's user, read by pid: the list row's fields and more. A field the
/// server couldn't read is absent.
public struct ProcessDetail: Codable, Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var path: String?
    /// Percent of one core since the previous snapshot of this process; absent on the first.
    public var cpuPercent: ProcessCPUPercent?
    /// What `memoryMetric` names.
    public var memoryBytes: DataBytes?
    public var startedAt: Date
    /// The arguments (never the environment) joined with spaces, at most
    /// `ProcessesService.maxCommandLineBytes`.
    public var commandLine: String?
    /// True when `commandLine` was cut.
    public var commandLineTruncated: Bool?
    public var memoryMetric: ProcessMemoryMetric
    public var residentBytes: DataBytes?
    public var threadCount: Int?
    public var openFileCount: Int?
    /// The process's current folder as the kernel resolves it (`/private/tmp`, not `/tmp`), read
    /// every snapshot. Absent when it can't be read: the process is gone or a zombie, or the
    /// server has no `ProcessesService.Group.workingDirectory`.
    public var workingDirectory: String?

    public init(pid: Int32, name: String, path: String? = nil, cpuPercent: ProcessCPUPercent? = nil,
                memoryBytes: DataBytes? = nil, startedAt: Date, commandLine: String? = nil,
                commandLineTruncated: Bool? = nil, memoryMetric: ProcessMemoryMetric, residentBytes: DataBytes? = nil,
                threadCount: Int? = nil, openFileCount: Int? = nil, workingDirectory: String? = nil) {
        self.pid = pid
        self.name = name
        self.path = path
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.startedAt = startedAt
        self.commandLine = commandLine
        self.commandLineTruncated = commandLineTruncated
        self.memoryMetric = memoryMetric
        self.residentBytes = residentBytes
        self.threadCount = threadCount
        self.openFileCount = openFileCount
        self.workingDirectory = workingDirectory
    }
}

/// What a descriptor refers to. Unknown values from a newer server decode as themselves.
public struct ProcessOpenFileKind: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let file = ProcessOpenFileKind(rawValue: "file")
    public static let socket = ProcessOpenFileKind(rawValue: "socket")
    public static let pipe = ProcessOpenFileKind(rawValue: "pipe")
    public static let other = ProcessOpenFileKind(rawValue: "other")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

public struct ProcessOpenFile: Codable, Sendable, Equatable {
    public var fd: Int32
    public var kind: ProcessOpenFileKind
    /// A file's or folder's path; absent for sockets, pipes and the rest.
    public var path: String?

    public init(fd: Int32, kind: ProcessOpenFileKind, path: String? = nil) {
        self.fd = fd
        self.kind = kind
        self.path = path
    }
}

/// The answer to `openFiles`.
public struct ProcessOpenFiles: Codable, Sendable, Equatable {
    /// By descriptor, at most `ProcessesService.maxOpenFiles`.
    public var files: [ProcessOpenFile]
    /// Every open descriptor, including any past the cap.
    public var totalCount: Int

    public init(files: [ProcessOpenFile], totalCount: Int) {
        self.files = files
        self.totalCount = totalCount
    }
}

public struct ProcessChild: Codable, Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var startedAt: Date

    public init(pid: Int32, name: String, startedAt: Date) {
        self.pid = pid
        self.name = name
        self.startedAt = startedAt
    }
}

/// The answer to `children`: the process's immediate children of the server's user.
public struct ProcessChildren: Codable, Sendable, Equatable {
    /// By pid, at most `ProcessesService.maxChildren`.
    public var children: [ProcessChild]
    public var totalCount: Int

    public init(children: [ProcessChild], totalCount: Int) {
        self.children = children
        self.totalCount = totalCount
    }
}
