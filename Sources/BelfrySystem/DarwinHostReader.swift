// DarwinHostReader.swift

#if canImport(Darwin)
import BelfryProtocol
import Darwin
import Foundation

/// The macOS `HostReader`: `host_processor_info` for CPU counters, `host_statistics64` and
/// `hw.memsize` for memory (used = active + wired + compressed), `vm.swapusage`,
/// `kern.memorystatus_vm_pressure_level`, `getloadavg`, `kern.boottime` and
/// `ProcessInfo.thermalState`, plus the CPU temperature and fans from `sensors`. All in-process.
public struct DarwinHostReader: HostReader {
    private let sensors: (any ThermalSensorReader)?

    /// `sensors` nil leaves the `thermal.sensors` group out.
    public init(sensors: (any ThermalSensorReader)? = DarwinThermalSensorReader()) {
        self.sensors = sensors
    }

    public var groups: [String] {
        [HostService.Group.memoryFree, HostService.Group.memoryActive, HostService.Group.memoryWired,
         HostService.Group.memoryCompressed, HostService.Group.swap, HostService.Group.pressure, HostService.Group.thermal]
            + (sensors == nil ? [] : [HostService.Group.thermalSensors])
    }

    public func read() throws -> HostReading {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ticks = Self.cpuTicks(host)
        var thermal = HostSnapshot.Thermal(state: Self.thermalState())
        if let sensors { thermal = sensors.read().applied(to: thermal) }
        return HostReading(coreCount: ticks?.count ?? ProcessInfo.processInfo.processorCount, cpuTicks: ticks,
                           memory: try Self.memory(host), swap: Self.swap(), pressure: Self.pressure(),
                           load: try Self.load(), thermal: thermal, bootedAt: try Self.bootedAt())
    }

    static func cpuTicks(_ host: host_t) -> [CPUTicks]? {
        var cores: natural_t = 0
        var info: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, &info, &count) == KERN_SUCCESS,
              let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(count) * MemoryLayout<integer_t>.stride))
        }
        let stride = Int(CPU_STATE_MAX)
        guard cores > 0, Int(count) >= Int(cores) * stride else { return nil }
        return (0..<Int(cores)).map { core in
            let base = core * stride
            func tick(_ state: Int32) -> UInt64 { UInt64(UInt32(bitPattern: info[base + Int(state)])) }
            return CPUTicks(user: tick(CPU_STATE_USER), system: tick(CPU_STATE_SYSTEM), idle: tick(CPU_STATE_IDLE),
                            nice: tick(CPU_STATE_NICE))
        }
    }

    static func memory(_ host: host_t) throws -> HostSnapshot.Memory {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { throw HostReaderError(call: "host_statistics64", code: result) }
        var pageSize: vm_size_t = 0
        let pageResult = host_page_size(host, &pageSize)
        guard pageResult == KERN_SUCCESS, pageSize > 0 else { throw HostReaderError(call: "host_page_size", code: pageResult) }
        let total: UInt64 = try sysctl("hw.memsize")
        let page = UInt64(pageSize)
        let active = UInt64(stats.active_count) * page
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page
        return HostSnapshot.Memory(totalBytes: total, usedBytes: min(total, active + wired + compressed),
                                   freeBytes: UInt64(stats.free_count) * page, activeBytes: active, wiredBytes: wired,
                                   compressedBytes: compressed)
    }

    static func swap() -> HostSnapshot.Swap? {
        guard let usage: xsw_usage = try? sysctl("vm.swapusage") else { return nil }
        return HostSnapshot.Swap(totalBytes: usage.xsu_total, usedBytes: usage.xsu_used)
    }

    static func pressure() -> HostMemoryPressure? {
        guard let level: Int32 = try? sysctl("kern.memorystatus_vm_pressure_level") else { return nil }
        switch level {
        case 1: return .normal
        case 2: return .warn
        case 4: return .critical
        default: return nil
        }
    }

    static func load() throws -> HostSnapshot.Load {
        var averages = [Double](repeating: 0, count: 3)
        guard getloadavg(&averages, 3) == 3 else { throw HostReaderError(call: "getloadavg", code: errno) }
        return HostSnapshot.Load(one: averages[0], five: averages[1], fifteen: averages[2])
    }

    static func bootedAt() throws -> Date {
        let boot: timeval = try sysctl("kern.boottime")
        return Date(timeIntervalSince1970: Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000)
    }

    static func thermalState() -> HostThermalState {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .other("unknown")
        }
    }

    private static func sysctl<Value>(_ name: String) throws -> Value {
        let value = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        defer { value.deallocate() }
        var size = MemoryLayout<Value>.size
        guard sysctlbyname(name, value, &size, nil, 0) == 0, size == MemoryLayout<Value>.size else {
            throw HostReaderError(call: name, code: errno)
        }
        return value.pointee
    }
}
#endif
