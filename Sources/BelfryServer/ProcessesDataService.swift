// ProcessesDataService.swift

import BelfryProtocol
import BelfrySystem
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// `processes/1` (see `ProcessesService`), read in-process by a `ProcessReader`:
///
/// - `list`: one shared producer for the server user's process table.
/// - `process`: one producer per target (a terminal, a pid or a name), each a `ProcessFollower`
///   that re-resolves the target every tick; `openFiles` and `children` answer for the process
///   the follower holds.
///
/// Offered only to controlOwn: observers get host aggregates and no process data. A `terminal`
/// target must be one the device may see (`Caller.canSee`); one it may not is `notFound`.
public final class ProcessesDataService: DataService {
    public let name = DataServiceName.processes
    public let version = ProcessesService.version
    private let meter: ProcessMeter
    private let reader: any ProcessReader
    private let terminals: (any PTYProvider)?
    private let now: @Sendable () -> Date
    /// The live follower per source, so requests answer for the process the producer holds. Weak:
    /// a follower lives as long as its producer's sample closure.
    private let followers = Mutex<[String: WeakFollower]>([:])

    /// `terminals` resolves `terminal` targets; without it they are refused `notFound`.
    public init(reader: any ProcessReader, terminals: (any PTYProvider)? = nil, limit: Int = ProcessesService.maxListCount,
                now: @escaping @Sendable () -> Date = { Date() }) {
        meter = ProcessMeter(reader: reader, limit: limit)
        self.reader = reader
        self.terminals = terminals
        self.now = now
    }

    public var features: [String] {
        reader.detailGroups.contains(ProcessesService.Group.workingDirectory) ? [ServerCapability.processesWorkingDirectory] : []
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        switch open.topic {
        case ProcessesService.listTopic: return try subscribeList(open)
        case ProcessesService.processTopic: return try await subscribeProcess(open, for: caller)
        default: throw DataError(code: .unknownRequest, message: "processes/1 topics: list, process")
        }
    }

    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        guard open.topic == ProcessesService.processTopic,
              [ProcessesService.Request.openFiles, ProcessesService.Request.children].contains(request.name) else {
            throw DataError(code: .unknownRequest, message: open.topic == ProcessesService.processTopic
                ? "process requests: openFiles, children" : nil)
        }
        let params = try Self.processParams(open)
        if case .terminal(let id) = params.target { _ = try await visibleTerminal(id, for: caller) }
        let follower = follower(for: params)
        guard let held = await follower.current(at: now()) else {
            throw DataError(code: .notFound, message: "the process isn't running")
        }
        guard !held.denied else {
            throw DataError(code: .notPermitted, message: "the process belongs to another user")
        }
        let value: any Encodable & Sendable
        if request.name == ProcessesService.Request.openFiles {
            switch reader.openFiles(of: held.pid, limit: ProcessesService.maxOpenFiles) {
            case .found(let files): value = files
            case .permissionDenied: throw DataError(code: .notPermitted, message: "the process belongs to another user")
            case .notFound: throw DataError(code: .notFound, message: "the process isn't running")
            }
        } else {
            do {
                value = ProcessIdentity.children(of: held.pid, in: try reader.identities())
            } catch {
                Self.logger.error("processes/1 children failed: \(String(describing: error), privacy: .public)")
                throw DataError(code: .failed, message: "the process table can't be read")
            }
        }
        do {
            return try JSONValue(encoding: value)
        } catch {
            throw DataError(code: .failed)
        }
    }

    // MARK: - list

    private func subscribeList(_ open: DataOpen) throws(DataError) -> DataSubscriptionPlan {
        let params: ProcessListParams
        do {
            params = try (open.params ?? .object([:])).decode(ProcessListParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {interval}")
        }
        let interval = try Self.interval(params.interval)
        let meter = self.meter
        let now = self.now
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version, groups: meter.groups),
                                    source: "processes", interval: interval) {
            do {
                return try BelfryJSON.encoder().encode(try meter.sample(at: now()))
            } catch {
                Self.logger.error("processes/1 sample failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
    }

    // MARK: - process

    private func subscribeProcess(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        let params = try Self.processParams(open)
        let interval = try Self.interval(params.interval)
        switch params.target {
        case .pid(let pid):
            if params.startedAt == nil, case .notFound = reader.inspect(pid) {
                throw DataError(code: .notFound, message: "no process \(pid)")
            }
        case .name: break
        case .terminal(let id): _ = try await visibleTerminal(id, for: caller)
        }
        let follower = follower(for: params)
        let now = self.now
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version, groups: reader.detailGroups),
                                    source: Self.source(params), interval: interval) {
            do {
                return try BelfryJSON.encoder().encode(try await follower.sample(at: now()))
            } catch let ended as DataEnded {
                throw ended
            } catch {
                Self.logger.error("processes/1 process sample failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
    }

    /// The running terminal `id`, or `notFound` when there is none this device may see.
    private func visibleTerminal(_ id: String, for caller: Caller) async throws(DataError) -> TerminalInfo {
        guard let terminals, let terminal = await terminals.terminals().first(where: { $0.id == id }),
              caller.canSee(terminal), terminal.state == .running else {
            throw DataError(code: .notFound, message: "no running terminal \(id)")
        }
        return terminal
    }

    private func follower(for params: ProcessParams) -> ProcessFollower {
        let key = Self.source(params)
        return followers.withLock { followers in
            followers = followers.filter { $0.value.follower != nil }
            if let follower = followers[key]?.follower { return follower }
            let follower = ProcessFollower(target: params.target, startedAt: params.startedAt, reader: reader,
                                           terminals: terminals)
            followers[key] = WeakFollower(follower: follower)
            return follower
        }
    }

    /// Never logged: it holds a terminal id, pid or process name. A pinned pid is its own source,
    /// keyed by the whole second `ProcessesService.startTimesMatch` compares.
    static func source(_ params: ProcessParams) -> String {
        switch params.target {
        case .terminal(let id): "process terminal \(id)"
        case .pid(let pid):
            if let startedAt = params.startedAt {
                "process pid \(pid) started \(startedAt.timeIntervalSince1970.rounded(.down))"
            } else {
                "process pid \(pid)"
            }
        case .name(let name): "process name \(name)"
        }
    }

    static func processParams(_ open: DataOpen) throws(DataError) -> ProcessParams {
        let params: ProcessParams
        do {
            params = try (open.params ?? .object([:])).decode(ProcessParams.self)
        } catch {
            throw DataError(code: .badParams,
                            message: "params are {target: {terminal: {id}} | {pid} | {name}, interval, startedAt}")
        }
        if params.startedAt != nil {
            guard case .pid = params.target else {
                throw DataError(code: .badParams, message: "startedAt applies only to a pid target")
            }
        }
        switch params.target {
        case .pid(let pid):
            guard pid > 0 else { throw DataError(code: .badParams, message: "pid must be positive") }
        case .name(let name):
            guard !name.isEmpty, name.utf8.count <= ProcessesService.maxNameBytes else {
                throw DataError(code: .badParams, message: "name must be 1 to \(ProcessesService.maxNameBytes) bytes")
            }
        case .terminal(let id):
            guard !id.isEmpty else { throw DataError(code: .badParams, message: "terminal id is empty") }
        }
        return params
    }

    static func interval(_ seconds: Double?) throws(DataError) -> Duration {
        let interval = seconds ?? ProcessesService.defaultIntervalSeconds
        guard ProcessesService.intervalRange.contains(interval) else {
            throw DataError(code: .badParams, message: "interval must be 1 to 60 seconds")
        }
        return .milliseconds(Int((interval * 1000).rounded()))
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}

struct WeakFollower: Sendable {
    weak var follower: ProcessFollower?
}

/// Follows one `ProcessTarget` for a `process` producer: resolves it each sample, reads the
/// process it holds, and keeps the CPU baseline and the last reading across samples.
actor ProcessFollower {
    /// The process the target holds, as of the last sample.
    struct Held: Sendable, Equatable {
        var pid: Int32
        var startedAt: Date?
        /// Another user's: only the pid may be sent.
        var denied: Bool
    }

    private struct Baseline {
        var pid: Int32
        var startedAt: Date
        var uptimeNanoseconds: UInt64
        var cpuNanoseconds: UInt64
    }

    let target: ProcessTarget
    /// A `pid` target's pinned start time: the first process read must match it.
    private let startedAt: Date?
    private let reader: any ProcessReader
    private let terminals: (any PTYProvider)?
    private var held: Held?
    private var sampled = false
    /// A `pid` target whose process has gone; it never comes back.
    private var exited = false
    private var baseline: Baseline?
    private var last: ProcessDetail?
    private var lastSeenAt: Date?

    init(target: ProcessTarget, startedAt: Date? = nil, reader: any ProcessReader, terminals: (any PTYProvider)?) {
        self.target = target
        self.startedAt = startedAt
        self.reader = reader
        self.terminals = terminals
    }

    /// The process a request answers for: the one the last sample held, sampling first if there
    /// has been none. Nil when the target holds no process.
    func current(at date: Date) async -> Held? {
        if !sampled { _ = try? await sample(at: date) }
        return held
    }

    /// Throws `DataEnded(targetEnded)` once a `terminal` target's terminal has ended or gone.
    func sample(at date: Date) async throws -> ProcessSnapshot {
        sampled = true
        switch target {
        case .pid(let pid):
            if !exited {
                switch reader.inspect(pid) {
                case .found(let reading) where held.map { $0.startedAt == reading.startedAt } ?? pinned(reading.startedAt):
                    return running(reading, at: date)
                case .permissionDenied where held.map(\.denied) ?? (startedAt == nil):
                    return denied(pid, at: date)
                default:
                    exited = true
                }
            }
            held = nil
            return ProcessSnapshot(runState: .exited, pid: pid, process: last, lastSeenAt: lastSeenAt, sampledAt: date)
        case .name(let name):
            if let current = held, case .found(let reading) = reader.inspect(current.pid),
               reading.startedAt == current.startedAt, reading.name == name {
                return running(reading, at: date)
            }
            held = nil
            if let match = ProcessIdentity.longestRunning(named: name, in: try reader.identities()),
               case .found(let reading) = reader.inspect(match.pid), reading.startedAt == match.startedAt {
                return running(reading, at: date)
            }
            return ProcessSnapshot(runState: .waiting, pid: last?.pid, process: last, lastSeenAt: lastSeenAt, sampledAt: date)
        case .terminal(let id):
            guard let terminals, await terminals.terminals().contains(where: { $0.id == id && $0.state == .running }) else {
                held = nil
                throw DataEnded(reason: .targetEnded, message: "the terminal has ended")
            }
            if let pid = await terminals.foregroundPid(of: id) {
                switch reader.inspect(pid) {
                case .found(let reading): return running(reading, at: date)
                case .permissionDenied: return denied(pid, at: date)
                case .notFound: break
                }
            }
            held = nil
            return ProcessSnapshot(runState: .noForeground, sampledAt: date)
        }
    }

    /// Whether a pid's first reading is the process the subscription was pinned to.
    private func pinned(_ readingStartedAt: Date) -> Bool {
        startedAt.map { ProcessesService.startTimesMatch($0, readingStartedAt) } ?? true
    }

    private func denied(_ pid: Int32, at date: Date) -> ProcessSnapshot {
        held = Held(pid: pid, startedAt: nil, denied: true)
        return ProcessSnapshot(runState: .permissionDenied, pid: pid, sampledAt: date)
    }

    private func running(_ reading: ProcessDetailReading, at date: Date) -> ProcessSnapshot {
        held = Held(pid: reading.pid, startedAt: reading.startedAt, denied: false)
        var cpuPercent: ProcessCPUPercent?
        if let before = baseline, before.pid == reading.pid, before.startedAt == reading.startedAt,
           let cpu = reading.cpuNanoseconds, cpu >= before.cpuNanoseconds,
           reading.uptimeNanoseconds > before.uptimeNanoseconds {
            let elapsed = reading.uptimeNanoseconds - before.uptimeNanoseconds
            cpuPercent = (Double(cpu - before.cpuNanoseconds) / Double(elapsed) * 1000).rounded() / 10
        }
        baseline = reading.cpuNanoseconds.map {
            Baseline(pid: reading.pid, startedAt: reading.startedAt, uptimeNanoseconds: reading.uptimeNanoseconds, cpuNanoseconds: $0)
        }
        let detail = ProcessDetail(
            pid: reading.pid, name: reading.name, path: reading.path, cpuPercent: cpuPercent, memoryBytes: reading.memoryBytes,
            startedAt: reading.startedAt, commandLine: reading.commandLine,
            commandLineTruncated: reading.commandLineTruncated ? true : nil, memoryMetric: reader.memoryMetric,
            residentBytes: reading.residentBytes, threadCount: reading.threadCount, openFileCount: reading.openFileCount,
            workingDirectory: reading.workingDirectory)
        last = detail
        lastSeenAt = date
        return ProcessSnapshot(runState: .running, pid: reading.pid, process: detail, lastSeenAt: date, sampledAt: date)
    }
}
