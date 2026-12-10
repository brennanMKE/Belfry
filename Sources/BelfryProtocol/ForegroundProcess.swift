// ForegroundProcess.swift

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

/// What runs in the foreground of a PTY, and where: the foreground process group from
/// `tcgetpgrp`, and a process's working directory (`proc_pidinfo` on macOS, `/proc/<pid>/cwd` on
/// Linux). Reads only; never signals or spawns. Nil whenever the kernel won't say, such as for
/// another user's process.
public enum ForegroundProcess {
    /// The foreground process group of the terminal `fd` is a master or slave of; its leader's
    /// pid is the group id.
    public static func group(ofTerminal fd: Int32) -> pid_t? {
        let group = tcgetpgrp(fd)
        return group > 0 ? group : nil
    }

    #if canImport(Darwin)
    public static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
    #else
    public static func workingDirectory(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlink("/proc/\(pid)/cwd", &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        let path = String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // A deleted folder reads as "/old/path (deleted)"; report nothing rather than a stale path.
        return path.hasPrefix("/") && !path.hasSuffix(" (deleted)") ? path : nil
    }
    #endif
}
