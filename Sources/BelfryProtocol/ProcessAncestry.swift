// ProcessAncestry.swift

#if canImport(Darwin)
import Darwin
#else
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#endif

/// What the caller check of a client request (issue 0187) knows about one process.
public struct ProcessFacts: Sendable, Equatable {
    public var pid: Int32
    public var parent: Int32
    /// When it started, in microseconds since 1970: with the pid, it names one process (0083).
    public var startTime: UInt64
    public var session: Int32
    /// Its executable's short name, as the kernel reports it.
    public var name: String

    public init(pid: Int32, parent: Int32, startTime: UInt64, session: Int32, name: String) {
        self.pid = pid
        self.parent = parent
        self.startTime = startTime
        self.session = session
        self.name = name
    }
}

/// A process's parent chain, read from the kernel (`sysctl` and `proc_pidinfo` on macOS, `/proc`
/// on Linux), to tell whether a local-tier caller (or the CLI itself) runs inside one of the
/// server's own terminals. Reads only; never signals or spawns.
public enum ProcessAncestry {
    #if canImport(Darwin)
    public static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// Nil for no such process, a zombie, or one the kernel won't describe.
    public static func facts(of pid: Int32) -> ProcessFacts? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        var name = cString(info.pbi_name)
        if name.isEmpty { name = cString(info.pbi_comm) }
        let session = getsid(pid)
        return ProcessFacts(pid: pid, parent: Int32(bitPattern: info.pbi_ppid),
                            startTime: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                            session: session, name: name)
    }

    private static func cString<Field>(_ field: Field) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    #else
    public static func parent(of pid: pid_t) -> pid_t? {
        facts(of: pid).map(\.parent)
    }

    /// From `/proc/<pid>/stat`: "pid (comm) state ppid pgrp session ... starttime ..."; comm may
    /// hold spaces and parentheses, so the fields start after the last ')'. The start time is in
    /// clock ticks since boot, made absolute with `btime` from `/proc/stat`.
    public static func facts(of pid: Int32) -> ProcessFacts? {
        guard pid > 0, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let open = stat.firstIndex(of: "("), let close = stat.lastIndex(of: ")") else { return nil }
        let name = String(stat[stat.index(after: open)..<close])
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 19, fields[0] != "Z", let ppid = Int32(fields[1]), let session = Int32(fields[3]),
              let ticks = UInt64(fields[19]), let boot = bootTime else { return nil }
        let hertz = UInt64(max(1, sysconf(Int32(_SC_CLK_TCK))))
        return ProcessFacts(pid: pid, parent: ppid, startTime: boot * 1_000_000 + ticks * 1_000_000 / hertz,
                            session: session, name: name)
    }

    private static var bootTime: UInt64? {
        guard let stat = try? String(contentsOfFile: "/proc/stat", encoding: .utf8),
              let line = stat.split(separator: "\n").first(where: { $0.hasPrefix("btime ") }) else { return nil }
        return UInt64(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
    }
    #endif

    /// `pid`, its parent, its parent's parent... up to (not including) launchd, at most `limit`.
    public static func lineage(of pid: pid_t, limit: Int = 64) -> [pid_t] {
        var chain = [pid]
        var current = pid
        while chain.count < limit, let parent = parent(of: current), parent > 1, !chain.contains(parent) {
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// Whether `pid` is part of the terminal whose shell is `shell` (issue 0187): it shares the
    /// shell's session, or it descends from the shell. The walk goes up the parent chain, and
    /// every process on it must have started no earlier than its parent, so a reused pid breaks
    /// it. A process whose parent exited was reparented to launchd or init and fails. With
    /// `startTime` (read when the caller connected), `pid` must still be that process.
    public static func isPart(_ pid: Int32, startTime: UInt64? = nil, ofShell shell: Int32, limit: Int = 64,
                              facts: (Int32) -> ProcessFacts? = facts(of:)) -> Bool {
        guard pid > 1, shell > 1, let caller = facts(pid), let shellFacts = facts(shell) else { return false }
        if let startTime, caller.startTime != startTime { return false }
        if caller.session > 0, caller.session == shellFacts.session { return true }
        var current = caller
        for _ in 0..<limit {
            if current.pid == shell { return current.startTime == shellFacts.startTime }
            guard current.parent > 1, let parent = facts(current.parent), parent.startTime <= current.startTime else {
                return false
            }
            current = parent
        }
        return false
    }
}
