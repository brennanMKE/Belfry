// DarwinProcessReader.swift

#if canImport(Darwin)
import BelfryProtocol
import Darwin
import Foundation

/// The macOS `ProcessReader`: `proc_listallpids`, then per pid `proc_pidinfo(PROC_PIDTBSDINFO)`
/// for the owner, name and start time, and for the user's own processes `proc_pidpath` and
/// `proc_pid_rusage(RUSAGE_INFO_V4)` for CPU time and `phys_footprint`. About 3 µs a process.
public struct DarwinProcessReader: ProcessReader {
    /// The effective user whose processes are listed.
    public let uid: uid_t

    public init(uid: uid_t = geteuid()) {
        self.uid = uid
    }

    public var groups: [String] { [ProcessesService.Group.path, ProcessesService.Group.cpu, ProcessesService.Group.memory] }

    public func read(limit: Int) throws -> ProcessTableReading {
        let pids = try Self.allPids().sorted()
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let timebase = Self.timebase()
        var processes: [ProcessReading] = []
        var total = 0
        for pid in pids where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid else { continue }
            total += 1
            guard processes.count < limit else { continue }
            let path = Self.path(pid)
            var name = Self.string(info.pbi_name)
            if name.isEmpty { name = Self.string(info.pbi_comm) }
            if name.isEmpty, let path { name = (path as NSString).lastPathComponent }
            let usage = Self.usage(pid)
            processes.append(ProcessReading(
                pid: pid, name: name, path: path,
                startedAt: Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000),
                cpuNanoseconds: usage.map { timebase.nanoseconds($0.ri_user_time &+ $0.ri_system_time) },
                memoryBytes: usage?.ri_phys_footprint))
        }
        return ProcessTableReading(uptimeNanoseconds: uptime, processes: processes, totalCount: total)
    }

    static func allPids() throws -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { throw ProcessReaderError(call: "proc_listallpids", code: errno) }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { throw ProcessReaderError(call: "proc_listallpids", code: errno) }
        return Array(pids.prefix(min(Int(count), pids.count)))
    }

    /// `PROC_PIDPATHINFO_MAXSIZE`, a macro Swift doesn't import, is `4 * MAXPATHLEN`.
    static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func usage(_ pid: pid_t) -> rusage_info_v4? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage : nil
    }

    /// A fixed-size C string field, up to its first NUL.
    static func string<Field>(_ field: Field) -> String {
        withUnsafeBytes(of: field) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// `rusage_info` CPU times are Mach absolute time units, which are nanoseconds only on Intel.
    struct Timebase {
        var numer: UInt32
        var denom: UInt32

        func nanoseconds(_ ticks: UInt64) -> UInt64 {
            guard numer != denom, denom > 0 else { return ticks }
            let (high, low) = ticks.multipliedFullWidth(by: UInt64(numer))
            return UInt64(denom).dividingFullWidth((high, low)).quotient
        }
    }

    static func timebase() -> Timebase {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS else { return Timebase(numer: 1, denom: 1) }
        return Timebase(numer: info.numer, denom: info.denom)
    }
}
#endif
