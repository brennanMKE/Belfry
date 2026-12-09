// ProcessAncestry.swift

import Darwin

/// A process's parent chain, read from the kernel (`sysctl`), to tell whether a local-tier caller
/// (or the CLI itself) runs inside one of the server's own terminals. Reads only; never signals or spawns.
public enum ProcessAncestry {
    public static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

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
}
