// DarwinProcessReader.swift

#if canImport(Darwin)
import BelfryProtocol
import Darwin
import Foundation

/// The macOS `ProcessReader`: `proc_listallpids`, then per pid `proc_pidinfo(PROC_PIDTBSDINFO)`
/// for the owner, name and start time, and for the user's own processes `proc_pidpath` and
/// `proc_pid_rusage(RUSAGE_INFO_V4)` for CPU time and `phys_footprint`. About 3 µs a process.
/// One process (`inspect`) adds `PROC_PIDTASKINFO` for threads, `PROC_PIDLISTFDS` for the
/// descriptor count, `KERN_PROCARGS2` for the arguments, stopping before the environment that
/// follows them, and `PROC_PIDVNODEPATHINFO` for the working directory
/// (`ForegroundProcess.workingDirectory(of:)`; the kernel's path, so the folder itself is never
/// touched and no privacy prompt can follow); `openFiles` adds `proc_pidfdinfo(PROC_PIDFDVNODEPATHINFO)` per file. Nothing past
/// `PROC_PIDTBSDINFO` is read for another user's process.
public struct DarwinProcessReader: ProcessReader {
    /// The effective user whose processes are listed.
    public let uid: uid_t
    private let workingDirectory: @Sendable (pid_t) -> String?

    /// `workingDirectory` reads one process's folder; tests replace it.
    public init(uid: uid_t = geteuid(),
                workingDirectory: @escaping @Sendable (pid_t) -> String? = { ForegroundProcess.workingDirectory(of: $0) }) {
        self.uid = uid
        self.workingDirectory = workingDirectory
    }

    public var groups: [String] { [ProcessesService.Group.path, ProcessesService.Group.cpu, ProcessesService.Group.memory] }

    public var detailGroups: [String] {
        groups + [ProcessesService.Group.commandLine, ProcessesService.Group.resident, ProcessesService.Group.threads,
                  ProcessesService.Group.openFiles, ProcessesService.Group.workingDirectory]
    }

    public var memoryMetric: ProcessMemoryMetric { .physFootprint }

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
                pid: pid, name: name, path: path, startedAt: Self.startedAt(info),
                cpuNanoseconds: usage.map { timebase.nanoseconds($0.ri_user_time &+ $0.ri_system_time) },
                memoryBytes: usage?.ri_phys_footprint))
        }
        return ProcessTableReading(uptimeNanoseconds: uptime, processes: processes, totalCount: total)
    }

    public func identities() throws -> [ProcessIdentity] {
        var identities: [ProcessIdentity] = []
        for pid in try Self.allPids().sorted() where pid > 0 {
            guard case .found(let info) = Self.bsdInfo(pid, uid: uid) else { continue }
            identities.append(ProcessIdentity(pid: pid, parentPid: Int32(bitPattern: info.pbi_ppid), name: Self.name(pid, info),
                                              startedAt: Self.startedAt(info)))
        }
        return identities
    }

    public func inspect(_ pid: Int32) -> ProcessLookup<ProcessDetailReading> {
        let info: proc_bsdinfo
        switch Self.bsdInfo(pid, uid: uid) {
        case .found(let found): info = found
        case .permissionDenied: return .permissionDenied
        case .notFound: return .notFound
        }
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let usage = Self.usage(pid)
        var task = proc_taskinfo()
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        let threads = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize ? Int(task.pti_threadnum) : nil
        let arguments = Self.arguments(pid).map { ProcessDetailReading.commandLine($0) }
        return .found(ProcessDetailReading(
            pid: pid, name: Self.name(pid, info), path: Self.path(pid), startedAt: Self.startedAt(info), uptimeNanoseconds: uptime,
            cpuNanoseconds: usage.map { Self.timebase().nanoseconds($0.ri_user_time &+ $0.ri_system_time) },
            memoryBytes: usage?.ri_phys_footprint, commandLine: arguments?.commandLine,
            commandLineTruncated: arguments?.truncated ?? false, residentBytes: usage?.ri_resident_size,
            threadCount: threads, openFileCount: Self.descriptors(pid)?.count, workingDirectory: workingDirectory(pid)))
    }

    public func openFiles(of pid: Int32, limit: Int) -> ProcessLookup<ProcessOpenFiles> {
        switch Self.bsdInfo(pid, uid: uid) {
        case .found: break
        case .permissionDenied: return .permissionDenied
        case .notFound: return .notFound
        }
        guard let descriptors = Self.descriptors(pid) else { return .notFound }
        let sorted = descriptors.sorted { $0.proc_fd < $1.proc_fd }
        let files = sorted.prefix(max(0, limit)).map { descriptor in
            switch Int32(bitPattern: descriptor.proc_fdtype) {
            case PROX_FDTYPE_VNODE:
                ProcessOpenFile(fd: descriptor.proc_fd, kind: .file, path: Self.vnodePath(pid, descriptor.proc_fd))
            case PROX_FDTYPE_SOCKET: ProcessOpenFile(fd: descriptor.proc_fd, kind: .socket)
            case PROX_FDTYPE_PIPE: ProcessOpenFile(fd: descriptor.proc_fd, kind: .pipe)
            default: ProcessOpenFile(fd: descriptor.proc_fd, kind: .other)
            }
        }
        return .found(ProcessOpenFiles(files: Array(files), totalCount: sorted.count))
    }

    /// The process's BSD info when it is the user's, running or stopped (not a zombie).
    static func bsdInfo(_ pid: pid_t, uid: uid_t) -> BSDLookup {
        guard pid > 0 else { return .notFound }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return errno == ESRCH || errno == 0 ? .notFound : .permissionDenied
        }
        guard info.pbi_status != UInt32(SZOMB) else { return .notFound }
        return info.pbi_uid == uid ? .found(info) : .permissionDenied
    }

    enum BSDLookup {
        case found(proc_bsdinfo)
        case permissionDenied
        case notFound
    }

    static func name(_ pid: pid_t, _ info: proc_bsdinfo) -> String {
        var name = string(info.pbi_name)
        if name.isEmpty { name = string(info.pbi_comm) }
        if name.isEmpty, let path = path(pid) { name = (path as NSString).lastPathComponent }
        return name
    }

    static func startedAt(_ info: proc_bsdinfo) -> Date {
        Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    static func descriptors(_ pid: pid_t) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return nil }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 16)
        let bytes = descriptors.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return nil }
        return Array(descriptors.prefix(min(Int(bytes) / stride, descriptors.count)))
    }

    static func vnodePath(_ pid: pid_t, _ fd: Int32) -> String? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        let path = string(info.pvip.vip_path)
        return path.isEmpty ? nil : path
    }

    /// The arguments from `KERN_PROCARGS2`: argc, the executable path, padding, then argc
    /// strings. The environment after them is never read into a string.
    static func arguments(_ pid: pid_t) -> [String]? {
        var argmax: Int32 = 0
        var argmaxSize = MemoryLayout<Int32>.size
        var argmaxName: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&argmaxName, 2, &argmax, &argmaxSize, nil, 0) == 0, argmax > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        var size = buffer.count
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < Int(argc), index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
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
