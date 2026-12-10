// FileReader.swift

import BelfryProtocol
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Reads paths for `files/1`, as the server's user. Paths come in expanded and absolute
/// (`FilesService.expandedPath`). Implementations block (a macOS privacy prompt can hold a call
/// for as long as nobody answers it), so callers run them off the serving path. They never open a
/// file for reading, never write, and never log a path.
public protocol FileReader: Sendable {
    /// The server user's home, resolved.
    var home: String { get }
    /// The home's spellings, resolved and as given, for judging paths by their text alone.
    var homes: [String] { get }
    func stat(_ path: String) -> FileStat
    func list(_ path: String, directoriesOnly: Bool, includeHidden: Bool, limit: Int) throws(FileReadError) -> FileListing
}

extension FileReader {
    public var homes: [String] { [home] }
}

public enum FileReadError: Error, Equatable, Sendable {
    case notFound
    case notADirectory
    /// The server's user may not read it, or macOS refused.
    case permissionDenied
    case failed(errno: Int32)
}

/// The POSIX `FileReader`: `realpath`, `stat`, `access`, `opendir` and `readdir`, and on macOS
/// `statfs` for `FileStat.protected`.
public struct LocalFileReader: FileReader {
    public let home: String
    public let homes: [String]

    /// `home` is the server user's home as given (`ShellProvider`'s); it is resolved here.
    public init(home: String) {
        homes = ProtectedLocations.homeSpellings(home)
        self.home = homes[0]
    }

    public func stat(_ path: String) -> FileStat {
        let (resolved, lookupErrno) = Self.resolve(path)
        var info = Self.statInfo()
        var exists = false
        var kind: FileKind?
        var denied = false
        if Self.stat(path, &info, follow: true) {
            exists = true
            kind = Self.kind(info.st_mode)
        } else {
            let error = errno
            if error == EACCES || error == EPERM {
                denied = true
            } else if Self.stat(path, &info, follow: false), Self.kind(info.st_mode) == .symlink {
                exists = true
                kind = .symlink
            }
        }
        if lookupErrno == EACCES || lookupErrno == EPERM { denied = true }
        let readable = exists && kind != .symlink
            && access(path, kind == .directory ? R_OK | X_OK : R_OK) == 0
        let toplevel = exists && !denied ? Self.repositoryToplevel(kind == .directory ? resolved : Self.parent(resolved)) : nil
        return FileStat(resolved: resolved, exists: exists, kind: kind, readable: readable, home: home,
                        homeRelative: homeRelative(resolved), repositoryToplevel: toplevel,
                        protected: ProtectedLocations.isProtected(expanded: path, resolved: resolved, homes: homes),
                        denied: denied ? true : nil)
    }

    public func list(_ path: String, directoriesOnly: Bool, includeHidden: Bool, limit: Int) throws(FileReadError) -> FileListing {
        guard let directory = opendir(path) else { throw Self.error(errno) }
        defer { closedir(directory) }
        let resolved = Self.resolve(path).resolved
        let descriptor = dirfd(directory)
        var entries: [FileEntry] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: pointer.pointee)) { String(cString: $0) }
            }
            if name == "." || name == ".." || (!includeHidden && name.hasPrefix(".")) { continue }
            var kind: FileKind
            switch Int32(entry.pointee.d_type) {
            case Int32(DT_DIR): kind = .directory
            case Int32(DT_REG): kind = .file
            case Int32(DT_LNK): kind = .symlink
            case Int32(DT_UNKNOWN):
                var info = Self.statInfo()
                guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                kind = Self.kind(info.st_mode)
            default: kind = .other
            }
            var target: FileKind?
            if kind == .symlink { target = targetKind(of: name, in: descriptor, folder: resolved) }
            if directoriesOnly, kind != .directory, target != .directory { continue }
            entries.append(FileEntry(name: name, kind: kind, targetKind: target))
        }
        entries.sort { $0.name < $1.name }
        return FileListing(resolved: resolved, entries: Array(entries.prefix(max(0, limit))), totalCount: entries.count)
    }

    /// What the symlink `name` points at, unless its target is in a protected location, where
    /// looking it up could raise a privacy prompt the user didn't ask for.
    private func targetKind(of name: String, in descriptor: Int32, folder: String) -> FileKind? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(PATH_MAX) + 1)
        let count = readlinkat(descriptor, name, &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        let bytes = buffer[0..<count].map { UInt8(bitPattern: $0) }
        let target = String(decoding: bytes, as: UTF8.self)
        let absolute = Self.normalized(target.hasPrefix("/") ? target : folder + "/" + target)
        guard !ProtectedLocations.mayPrompt(absolute, homes: homes) else { return nil }
        var info = Self.statInfo()
        guard fstatat(descriptor, name, &info, 0) == 0 else { return nil }
        return Self.kind(info.st_mode)
    }

    private func homeRelative(_ resolved: String) -> String? {
        guard home != "/" else { return nil }
        if resolved == home { return "~" }
        guard resolved.hasPrefix(home + "/") else { return nil }
        return "~" + resolved.dropFirst(home.count)
    }

    // MARK: - Paths

    /// The physical path, and `realpath`'s errno when the whole path didn't resolve. A missing
    /// tail is appended, `.` and `..` applied, under the deepest prefix that does resolve.
    static func resolve(_ path: String) -> (resolved: String, errno: Int32?) {
        if let real = realpath(path) { return (real, nil) }
        let failure = errno
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for count in stride(from: components.count - 1, through: 0, by: -1) {
            let prefix = "/" + components[0..<count].joined(separator: "/")
            guard let base = realpath(prefix) else { continue }
            return (normalized(base + "/" + components[count...].joined(separator: "/")), failure)
        }
        return (normalized(path), failure)
    }

    static func normalized(_ path: String) -> String {
        FilesService.normalizedPath(path)
    }

    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    /// The nearest folder at or above `folder` holding a `.git` folder or file; nil inside a
    /// `.git` folder, as git has no working tree there.
    static func repositoryToplevel(_ folder: String) -> String? {
        var current = folder
        while true {
            if current.split(separator: "/").last == ".git" { return nil }
            var info = statInfo()
            if stat((current == "/" ? "" : current) + "/.git", &info, follow: false) { return current }
            if current == "/" { return nil }
            current = parent(current)
        }
    }

    static func realpath(_ path: String) -> String? {
        #if canImport(Darwin)
        guard let pointer = Darwin.realpath(path, nil) else { return nil }
        #elseif canImport(Glibc)
        guard let pointer = Glibc.realpath(path, nil) else { return nil }
        #else
        guard let pointer = Musl.realpath(path, nil) else { return nil }
        #endif
        defer { free(pointer) }
        return String(cString: pointer)
    }

    private static func statInfo() -> stat_t {
        stat_t()
    }

    private static func stat(_ path: String, _ info: inout stat_t, follow: Bool) -> Bool {
        (follow ? fstatat(AT_FDCWD, path, &info, 0) : fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW)) == 0
    }

    static func kind(_ mode: mode_t) -> FileKind {
        switch mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFREG: .file
        case S_IFLNK: .symlink
        default: .other
        }
    }

    private static func error(_ code: Int32) -> FileReadError {
        switch code {
        case ENOENT: .notFound
        case ENOTDIR: .notADirectory
        case EACCES, EPERM: .permissionDenied
        default: .failed(errno: code)
        }
    }
}

typealias stat_t = stat

/// The places macOS guards with a privacy prompt (TCC): reading inside them asks the person at
/// the server's screen. Elsewhere there are none, and `FileStat.protected` is absent.
public enum ProtectedLocations {
    /// Under the home folder.
    static let homeFolders = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"]

    /// `FileStat.protected`: either spelling is in a guarded home folder, or the resolved path
    /// is on a volume other than the system's.
    static func isProtected(expanded: String, resolved: String, homes: [String]) -> Bool? {
        #if os(macOS)
        inHomeFolder(expanded, homes: homes) || inHomeFolder(resolved, homes: homes) || onOtherVolume(resolved)
        #else
        nil
        #endif
    }

    /// `home` resolved, then as given when that differs, without a trailing `/`.
    public static func homeSpellings(_ home: String) -> [String] {
        let trimmed = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        let resolved = LocalFileReader.realpath(trimmed) ?? trimmed
        return resolved == trimmed ? [trimmed] : [resolved, trimmed]
    }

    /// The early exit taken before any file system call: whether looking the absolute,
    /// `~`-expanded `path` up could prompt, judged from its text alone. Each folder the lookup
    /// passes through counts, with `.` and `..` applied on the way, so `~/Documents/../x` (which
    /// searches ~/Documents) is guarded as much as `~/Documents/x`. Symlinks can't be seen without
    /// touching the disk, so false never means a path is safe, and true never grants anything.
    public static func mayPromptBeforeLookup(_ path: String, homes: [String]) -> Bool {
        #if os(macOS)
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
            if mayPrompt("/" + parts.joined(separator: "/"), homes: homes) { return true }
        }
        return false
        #else
        false
        #endif
    }

    /// Whether looking `path` up could prompt, judged from the string alone: a guarded home
    /// folder or anything under `/Volumes`.
    public static func mayPrompt(_ path: String, homes: [String]) -> Bool {
        #if os(macOS)
        inHomeFolder(path, homes: homes) || path.hasPrefix("/Volumes/")
        #else
        false
        #endif
    }

    static func inHomeFolder(_ path: String, homes: [String]) -> Bool {
        homes.contains { home in
            homeFolders.contains { folder in
                let root = (home == "/" ? "" : home) + "/" + folder
                return path == root || path.hasPrefix(root + "/")
            }
        }
    }

    #if os(macOS)
    /// The mount holding `path`'s deepest existing folder isn't the system volume or its data
    /// volume (an external disk, a disk image, a network share).
    static func onOtherVolume(_ path: String) -> Bool {
        var current = path
        var info = statfs()
        while statfs(current, &info) != 0 {
            guard current != "/" else { return false }
            current = LocalFileReader.parent(current)
        }
        let mount = withUnsafePointer(to: &info.f_mntonname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: pointer.pointee)) { String(cString: $0) }
        }
        return !(mount == "/" || mount.hasPrefix("/System/Volumes/"))
    }
    #endif
}
