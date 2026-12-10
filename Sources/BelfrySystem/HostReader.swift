// HostReader.swift

import BelfryProtocol
import Foundation
import Synchronization

/// One core's cumulative CPU time in ticks since boot. macOS counters are 32-bit and wrap.
public struct CPUTicks: Sendable, Equatable {
    public var user: UInt64
    public var system: UInt64
    public var idle: UInt64
    public var nice: UInt64

    public init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }
}

/// What a `HostReader` reads at one moment: raw CPU counters, the rest as `host/1` sends it.
public struct HostReading: Sendable, Equatable {
    public var coreCount: Int
    /// Per core, in the platform's order; nil when the counters can't be read.
    public var cpuTicks: [CPUTicks]?
    public var memory: HostSnapshot.Memory
    public var swap: HostSnapshot.Swap?
    public var pressure: HostMemoryPressure?
    public var load: HostSnapshot.Load
    public var thermal: HostSnapshot.Thermal?
    public var bootedAt: Date

    public init(coreCount: Int, cpuTicks: [CPUTicks]?, memory: HostSnapshot.Memory, swap: HostSnapshot.Swap? = nil,
                pressure: HostMemoryPressure? = nil, load: HostSnapshot.Load, thermal: HostSnapshot.Thermal? = nil,
                bootedAt: Date) {
        self.coreCount = coreCount
        self.cpuTicks = cpuTicks
        self.memory = memory
        self.swap = swap
        self.pressure = pressure
        self.load = load
        self.thermal = thermal
        self.bootedAt = bootedAt
    }
}

/// Reads the host in-process, without spawning (no `top`, no `vm_stat`). The macOS reader is
/// `DarwinHostReader`; a Linux one (`/proc/stat`, `/proc/meminfo`, PSI, `/proc/loadavg`) comes later.
public protocol HostReader: Sendable {
    /// The `HostService.Group`s this reader fills.
    var groups: [String] { get }
    /// Throws when the readings every snapshot needs (memory, load, boot time) fail.
    func read() throws -> HostReading
}

public struct HostReaderError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The call that failed (`host_statistics64`, `hw.memsize`); never a path or user data.
    public var call: String
    public var code: Int32

    public init(call: String, code: Int32) {
        self.call = call
        self.code = code
    }

    public var description: String { "\(call) failed (\(code))" }
}

/// Turns readings into `host/1` snapshots, computing CPU percent from the counters' change since
/// the previous reading. The baseline lives as long as the meter, so pausing every subscriber
/// keeps it and the first snapshot after a resume still has CPU (averaged over the pause).
public final class HostMeter: Sendable {
    private let reader: any HostReader
    private let baseline = Mutex<[CPUTicks]?>(nil)

    public init(reader: any HostReader) {
        self.reader = reader
    }

    public var groups: [String] { reader.groups }

    public func sample(at date: Date) throws -> HostSnapshot {
        snapshot(try reader.read(), at: date)
    }

    func snapshot(_ reading: HostReading, at date: Date) -> HostSnapshot {
        let previous = baseline.withLock { stored in
            defer { stored = reading.cpuTicks }
            return stored
        }
        var cpu = HostSnapshot.CPU(coreCount: reading.coreCount)
        if let previous, let current = reading.cpuTicks, let usage = Self.usage(from: previous, to: current) {
            cpu.aggregatePercent = usage.aggregate
            cpu.perCorePercent = usage.perCore
        }
        return HostSnapshot(cpu: cpu, memory: reading.memory, swap: reading.swap, pressure: reading.pressure,
                            load: reading.load, thermal: reading.thermal,
                            uptimeSeconds: max(0, Int(date.timeIntervalSince(reading.bootedAt))), sampledAt: date)
    }

    /// Nil when the core count changed or a counter went backwards by more than a 32-bit wrap.
    static func usage(from previous: [CPUTicks], to current: [CPUTicks]) -> (aggregate: HostPercent, perCore: [HostPercent])? {
        guard previous.count == current.count, !current.isEmpty else { return nil }
        var perCore: [HostPercent] = []
        var busyTotal: UInt64 = 0
        var allTotal: UInt64 = 0
        for (before, after) in zip(previous, current) {
            guard let user = delta(before.user, after.user), let system = delta(before.system, after.system),
                  let idle = delta(before.idle, after.idle), let nice = delta(before.nice, after.nice) else { return nil }
            let busy = user + system + nice
            let total = busy + idle
            perCore.append(percent(busy, of: total))
            busyTotal += busy
            allTotal += total
        }
        return (percent(busyTotal, of: allTotal), perCore)
    }

    private static func delta(_ before: UInt64, _ after: UInt64) -> UInt64? {
        if after >= before { return after - before }
        guard before <= UInt64(UInt32.max), after <= UInt64(UInt32.max) else { return nil }
        return (after + (1 << 32)) - before
    }

    /// Rounded to a tenth, 0 when no time passed.
    private static func percent(_ part: UInt64, of whole: UInt64) -> HostPercent {
        guard whole > 0 else { return 0 }
        return (Double(part) / Double(whole) * 1000).rounded() / 10
    }
}
