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
    /// The server's user may not read it.
    case permissionDenied
    /// macOS refused it (`EPERM`).
    case notPermitted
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
    public static func resolve(_ path: String) -> (resolved: String, errno: Int32?) {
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
        case ENOENT, ELOOP, ENAMETOOLONG: .notFound
        case ENOTDIR: .notADirectory
        case EACCES: .permissionDenied
        case EPERM: .notPermitted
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
    /// touching the disk (`mayPromptOnLookup` follows them), so false never means a path is safe,
    /// and true never grants anything. A place in `known` doesn't count.
    public static func mayPromptBeforeLookup(_ path: String, homes: [String], known: KnownAccess? = nil) -> Bool {
        #if os(macOS)
        let isKnown = known?.check(homes: homes) ?? { _ in false }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
            let current = "/" + parts.joined(separator: "/")
            if mayPrompt(current, homes: homes), !isKnown(current) { return true }
        }
        return false
        #else
        false
        #endif
    }

    /// The most symlinks the walk follows, as `MAXSYMLINKS` on Linux (Darwin's is 32), so the
    /// walk always goes at least as far as the kernel's own lookup.
    public static let maxSymlinkHops = 40

    /// The early exit before a lookup, with symlinks followed safely: true when the text check
    /// (`mayPromptBeforeLookup`) is, or when resolving `path` one component at a time reaches a
    /// guarded folder or a mount other than the system's. Each component is judged from its text
    /// before `fileSystem` sees it, so `lstat` and `readlink` only touch components already known
    /// to be outside guarded folders, never a link's target before it is judged, and never
    /// anything inside a guarded folder. A walk that can't go on (a missing component, a loop past
    /// `maxSymlinkHops`, a path past `FilesService.maxPathBytes`) is false, leaving the real lookup
    /// to fail the same way, having followed only components the walk already judged. True never
    /// grants anything, and false never means a path is safe. A place in `known` is walked through
    /// like any other folder; one it leads to is judged for itself. Always false off macOS.
    public static func mayPromptOnLookup(_ path: String, homes: [String], fileSystem: LookupFileSystem = .system,
                                         known: KnownAccess? = nil) -> Bool {
        #if os(macOS)
        if mayPromptBeforeLookup(path, homes: homes, known: known) { return true }
        let isKnown = known?.check(homes: homes) ?? { _ in false }
        var resolved: [String] = []
        var pending = path.split(separator: "/").reversed().map(String.init)
        var hops = 0
        while let part = pending.popLast() {
            switch part {
            case ".": continue
            case "..":
                _ = resolved.popLast()
                continue
            default: resolved.append(part)
            }
            let current = "/" + resolved.joined(separator: "/")
            if mayPrompt(current, homes: homes), !isKnown(current) { return true }
            guard current.utf8.count <= FilesService.maxPathBytes else { return false }
            switch fileSystem.step(current) {
            case .present: continue
            case .stops: return false
            case .otherVolume:
                if !isKnown(current) { return true }
            case .unfollowable: return true
            case .symlink(let target):
                hops += 1
                guard hops <= maxSymlinkHops else { return false }
                resolved.removeLast()
                if target.hasPrefix("/") { resolved.removeAll() }
                pending.append(contentsOf: target.split(separator: "/").reversed().map(String.init))
            }
        }
        return false
        #else
        false
        #endif
    }

    /// Whether looking `path` up could prompt, judged from the string alone: a guarded home
    /// folder (also spelled through the data volume, `/System/Volumes/Data/Users/...`) or
    /// anything under `/Volumes`. Names are compared component by component as case-insensitive
    /// APFS compares them (`folded`), so `/users/CAM/documents` is guarded and `~/Documentsx` isn't.
    public static func mayPrompt(_ path: String, homes: [String]) -> Bool {
        #if os(macOS)
        let parts = foldedComponents(path)
        let homes = homes.map(foldedComponents)
        return inHomeFolder(parts, homes: homes) || (parts.count > 1 && parts[0] == volumes)
            || (parts.starts(with: dataVolume) && inHomeFolder(Array(parts.dropFirst(dataVolume.count)), homes: homes))
        #else
        false
        #endif
    }

    static let volumes = folded("Volumes")
    static let dataVolume = foldedComponents("/System/Volumes/Data")
    static let foldedHomeFolders = homeFolders.map(foldedComponents)

    static func inHomeFolder(_ path: String, homes: [String]) -> Bool {
        inHomeFolder(foldedComponents(path), homes: homes.map(foldedComponents))
    }

    static func inHomeFolder(_ parts: [String], homes: [[String]]) -> Bool {
        homes.contains { home in
            foldedHomeFolders.contains { folder in parts.starts(with: home + folder) }
        }
    }

    /// A name as case-insensitive APFS compares it: a full case fold (`ſ` is `s`, `ß` is `ss`),
    /// and `==` on the results, which treats NFC and NFD as the same string. Only case is
    /// folded; accents and width stay distinct. This matches Batty's client-side check. On a
    /// case-sensitive volume it is conservative: `~/documents` is another folder there, but it
    /// is still guarded and needs `touch`.
    static func folded(_ name: some StringProtocol) -> String {
        String(name).folding(options: [.caseInsensitive], locale: nil)
    }

    static func foldedComponents(_ path: String) -> [String] {
        path.split(separator: "/").map(folded)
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
        return !isSystemMount(info)
    }

    static func isSystemMount(_ info: statfs) -> Bool {
        var info = info
        let mount = withUnsafePointer(to: &info.f_mntonname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: pointer.pointee)) { String(cString: $0) }
        }
        return mount == "/" || mount.hasPrefix("/System/Volumes/")
    }
    #endif
}

/// What one `lstat` of a path, and its `readlink` when it is a symlink, found for
/// `ProtectedLocations.mayPromptOnLookup`.
public enum LookupStep: Equatable, Sendable {
    /// A symlink, with its target as written: absolute, or relative to the link's folder.
    case symlink(target: String)
    /// Anything else, on the system volume or its data volume.
    case present
    /// A folder on another mount (an external disk, a disk image, a network share).
    case otherVolume
    /// The lookup stops here (missing, not a folder, not searchable), as `realpath`'s would.
    case stops
    /// A symlink whose target can't be read or isn't UTF-8, so the walk can't follow it.
    case unfollowable
}

/// The file system calls of the walk in `ProtectedLocations.mayPromptOnLookup`, injectable for
/// tests. `system` makes one `lstat` per path, then a `readlink` for a symlink or, on macOS, a
/// `statfs` for a folder. It never logs a path.
public struct LookupFileSystem: Sendable {
    public var step: @Sendable (String) -> LookupStep

    public init(step: @escaping @Sendable (String) -> LookupStep) {
        self.step = step
    }

    public static let system = LookupFileSystem { path in
        var info = stat_t()
        guard lstat(path, &info) == 0 else { return .stops }
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlink(path, &buffer, buffer.count - 1)
            guard count > 0, count < buffer.count - 1,
                  let target = String(validating: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self) else {
                return .unfollowable
            }
            return .symlink(target: target)
        case S_IFDIR:
            #if os(macOS)
            var volume = statfs()
            guard statfs(path, &volume) == 0 else { return .otherVolume }
            return ProtectedLocations.isSystemMount(volume) ? .present : .otherVolume
            #else
            return .present
            #endif
        default:
            return .present
        }
    }
}
