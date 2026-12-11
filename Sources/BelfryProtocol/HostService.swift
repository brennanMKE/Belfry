// HostService.swift

import Foundation

/// `host/1`: the server's CPU, memory, swap, memory pressure, load, thermal state, CPU
/// temperature and fans, and uptime.
///
/// Open `{service: "host", version: 1, topic: "metrics", params: HostParams}`; every snapshot is
/// a `HostSnapshot`. Offered to devices with controlOwn and to observers (observeOthers or
/// observeLocal): everything in it is a host-wide aggregate, and no process appears in it.
public enum HostService {
    public static let version = 1
    public static let topic = "metrics"
    /// Seconds between snapshots when `HostParams.interval` is absent.
    public static let defaultIntervalSeconds: Double = 1
    public static let intervalRange: ClosedRange<Double> = 1...60

    /// The optional field groups a server fills, sent in `DataOpened.groups` so a client lays a
    /// view out before the first snapshot. A group missing there is absent from every snapshot.
    public enum Group {
        public static let memoryAvailable = "memory.available"
        public static let memoryFree = "memory.free"
        public static let memoryActive = "memory.active"
        public static let memoryWired = "memory.wired"
        public static let memoryCompressed = "memory.compressed"
        public static let memoryCached = "memory.cached"
        public static let memoryBuffers = "memory.buffers"
        public static let swap = "swap"
        public static let pressure = "pressure"
        public static let thermal = "thermal"
        /// `Thermal.cpuTemperatureCelsius`, `fanCount` and `fanRPM`. Listed whenever the server
        /// has a sensor reader; a snapshot still leaves out each one it couldn't read (a virtual
        /// machine reads none).
        public static let thermalSensors = "thermal.sensors"
    }
}

/// The params of a `host/1` `metrics` subscription.
public struct HostParams: Codable, Sendable, Equatable {
    /// Seconds between snapshots, 1 to 60; `HostService.defaultIntervalSeconds` when absent.
    public var interval: Double?

    public init(interval: Double? = nil) {
        self.interval = interval
    }
}

/// One `host/1` snapshot. CPU percentages are computed on the server over the time since the
/// previous sample; a field the server's platform can't measure is absent.
public struct HostSnapshot: Codable, Sendable, Equatable {
    public struct CPU: Codable, Sendable, Equatable {
        /// Logical cores.
        public var coreCount: Int
        /// All cores, 0 to 100. Absent until the server has a baseline (the first snapshot after
        /// it starts) or when the counters can't be read.
        public var aggregatePercent: HostPercent?
        /// Each core in the server's order, 0 to 100; absent when `aggregatePercent` is.
        public var perCorePercent: [HostPercent]?

        public init(coreCount: Int, aggregatePercent: HostPercent? = nil, perCorePercent: [HostPercent]? = nil) {
            self.coreCount = coreCount
            self.aggregatePercent = aggregatePercent
            self.perCorePercent = perCorePercent
        }
    }

    /// Bytes. On macOS `usedBytes` is active + wired + compressed.
    public struct Memory: Codable, Sendable, Equatable {
        public var totalBytes: DataBytes
        public var usedBytes: DataBytes
        /// Linux `MemAvailable`; macOS has no equivalent.
        public var availableBytes: DataBytes?
        public var freeBytes: DataBytes?
        public var activeBytes: DataBytes?
        /// macOS.
        public var wiredBytes: DataBytes?
        /// macOS: memory held by the compressor.
        public var compressedBytes: DataBytes?
        /// Linux.
        public var cachedBytes: DataBytes?
        /// Linux.
        public var buffersBytes: DataBytes?

        public init(totalBytes: DataBytes, usedBytes: DataBytes, availableBytes: DataBytes? = nil,
                    freeBytes: DataBytes? = nil, activeBytes: DataBytes? = nil, wiredBytes: DataBytes? = nil,
                    compressedBytes: DataBytes? = nil, cachedBytes: DataBytes? = nil, buffersBytes: DataBytes? = nil) {
            self.totalBytes = totalBytes
            self.usedBytes = usedBytes
            self.availableBytes = availableBytes
            self.freeBytes = freeBytes
            self.activeBytes = activeBytes
            self.wiredBytes = wiredBytes
            self.compressedBytes = compressedBytes
            self.cachedBytes = cachedBytes
            self.buffersBytes = buffersBytes
        }
    }

    public struct Swap: Codable, Sendable, Equatable {
        public var totalBytes: DataBytes
        public var usedBytes: DataBytes

        public init(totalBytes: DataBytes, usedBytes: DataBytes) {
            self.totalBytes = totalBytes
            self.usedBytes = usedBytes
        }
    }

    /// Load averages over 1, 5 and 15 minutes.
    public struct Load: Codable, Sendable, Equatable {
        public var one: Double
        public var five: Double
        public var fifteen: Double

        public init(one: Double, five: Double, fifteen: Double) {
            self.one = one
            self.five = five
            self.fifteen = fifteen
        }
    }

    /// The thermal state and, in the `thermal.sensors` group (`ServerCapability.hostThermalSensors`),
    /// the CPU temperature and fans. A field that can't be read is absent, never 0.
    public struct Thermal: Codable, Sendable, Equatable {
        public var state: HostThermalState?
        /// The hottest CPU die sensor in degrees Celsius, to a tenth.
        public var cpuTemperatureCelsius: Double?
        /// The fans the host has; 0 on a fanless Mac. Absent when they can't be counted.
        public var fanCount: Int?
        /// The fastest fan in whole RPM; absent with no fans or when it can't be read.
        public var fanRPM: Double?

        public init(state: HostThermalState? = nil, cpuTemperatureCelsius: Double? = nil, fanCount: Int? = nil,
                    fanRPM: Double? = nil) {
            self.state = state
            self.cpuTemperatureCelsius = cpuTemperatureCelsius
            self.fanCount = fanCount
            self.fanRPM = fanRPM
        }
    }

    public var cpu: CPU
    public var memory: Memory
    public var swap: Swap?
    public var pressure: HostMemoryPressure?
    public var load: Load
    public var thermal: Thermal?
    /// Whole seconds since the server booted, sleep included.
    public var uptimeSeconds: Int
    public var sampledAt: Date

    public init(cpu: CPU, memory: Memory, swap: Swap? = nil, pressure: HostMemoryPressure? = nil, load: Load,
                thermal: Thermal? = nil, uptimeSeconds: Int, sampledAt: Date) {
        self.cpu = cpu
        self.memory = memory
        self.swap = swap
        self.pressure = pressure
        self.load = load
        self.thermal = thermal
        self.uptimeSeconds = uptimeSeconds
        self.sampledAt = sampledAt
    }
}

/// The kernel's memory pressure: macOS `kern.memorystatus_vm_pressure_level`, Linux PSI later.
/// Decodes any string, so a client keeps working when a newer server sends a level it doesn't know.
public enum HostMemoryPressure: Sendable, Hashable, Codable, RawRepresentable, CustomStringConvertible {
    case normal
    case warn
    case critical
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "normal": self = .normal
        case "warn": self = .warn
        case "critical": self = .critical
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .normal: "normal"
        case .warn: "warn"
        case .critical: "critical"
        case .other(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// macOS `ProcessInfo.thermalState`. Decodes any string.
public enum HostThermalState: Sendable, Hashable, Codable, RawRepresentable, CustomStringConvertible {
    case nominal
    case fair
    case serious
    case critical
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "nominal": self = .nominal
        case "fair": self = .fair
        case "serious": self = .serious
        case "critical": self = .critical
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        case .other(let value): value
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}
