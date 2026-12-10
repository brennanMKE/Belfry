// FilesService.swift

import Foundation

/// `files/1`: check or list a folder on the server, as the server's user.
///
/// Open `{service: "files", version: 1, topic: "paths"}` with no params. The subscription sends no
/// snapshots; it only carries requests:
///
/// - `stat` with `FileStatParams`: answers `FileStat`.
/// - `list` with `FileListParams`: answers `FileListing`, at most `maxListEntries` entries.
///
/// Path rules (`expandedPath(_:home:)`): a path is a non-empty string of at most `maxPathBytes`
/// UTF-8 bytes with no NUL. `~` and a leading `~/` mean the server user's home; `~user` is refused.
/// After that the path must be absolute: there is no current folder. `.`, `..` and symlinks are
/// resolved as the file system does (`realpath`), so `resolved` is the physical path. There is no
/// scoping beyond the server user's own access: a device with controlOwn can already open a shell
/// as that user. Nothing is ever opened for reading except a folder's entry names, and nothing is
/// written. Paths are never logged.
///
/// Protected locations (`FileStat.protected`) are judged from the path's text first: `~` expanded,
/// `.` and `..` applied lexically, and every folder the lookup would pass through counted. For such
/// a path `stat` answers without touching the file system (`FileStat.accessUnknown`) and `list`
/// fails `needsPermissionOnServer`, unless the request sets `touch`: then the server looks, and
/// macOS may show its privacy prompt on the server's screen. This check is only an early exit; a
/// symlink into a protected location isn't seen until the path is looked up.
///
/// Every request runs off the serving path with a deadline of `deadlineSeconds`; one that misses
/// it (macOS may be showing a privacy prompt on the server's screen) fails `timedOut`. At most
/// `maxConcurrentReads` reads run at once, counting ones abandoned at their deadline; past that a
/// request fails `limit`.
///
/// Offered only to devices with controlOwn. There is no `watch` in version 1.
public enum FilesService {
    public static let version = 1
    public static let topic = "paths"

    public enum Request {
        /// `FileStatParams`; answers `FileStat`.
        public static let stat = "stat"
        /// `FileListParams`; answers `FileListing`.
        public static let list = "list"
    }

    /// The most entries a `list` answer carries, first by name; `totalCount` says how many matched.
    public static let maxListEntries = 1_000
    /// The longest accepted path, in UTF-8 bytes.
    public static let maxPathBytes = 4_096
    /// How long a request may take before it fails `timedOut`.
    public static let deadlineSeconds = 5
    /// File system reads in flight at once on a server, including ones that missed their deadline.
    public static let maxConcurrentReads = 4

    /// `path` with a leading `~` expanded to `home`, or nil when it breaks the path rules: empty,
    /// longer than `maxPathBytes`, holding a NUL, `~user`, or relative after expansion.
    public static func expandedPath(_ path: String, home: String) -> String? {
        guard !path.isEmpty, path.utf8.count <= maxPathBytes, !path.utf8.contains(0) else { return nil }
        let expanded: String
        if path == "~" {
            expanded = home
        } else if path.hasPrefix("~/") {
            let base = home.hasSuffix("/") ? String(home.dropLast()) : home
            expanded = base + path.dropFirst()
        } else if path.hasPrefix("~") {
            return nil
        } else {
            expanded = path
        }
        guard expanded.hasPrefix("/"), expanded.utf8.count <= maxPathBytes else { return nil }
        return expanded
    }

    /// An absolute `path` with empty and `.` components dropped and `..` applied lexically; `..`
    /// at the root stays at the root. Symlinks aren't followed.
    public static func normalizedPath(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}

/// The params of `stat`.
public struct FileStatParams: Codable, Sendable, Equatable {
    /// Absolute, or starting with `~`.
    public var path: String
    /// Look the path up even when it is in a protected location, which may show macOS's privacy
    /// prompt on the server's screen. Default false: a protected path answers `accessUnknown`.
    public var touch: Bool?

    public init(path: String, touch: Bool? = nil) {
        self.path = path
        self.touch = touch
    }
}

/// The params of `list`.
public struct FileListParams: Codable, Sendable, Equatable {
    /// Absolute, or starting with `~`; must be a folder.
    public var path: String
    /// Only folders, and symlinks to folders. Default false.
    public var directoriesOnly: Bool?
    /// Also names starting with `.`. Default false.
    public var includeHidden: Bool?
    /// List the folder even when it is in a protected location, which may show macOS's privacy
    /// prompt on the server's screen. Default false: a protected folder fails
    /// `needsPermissionOnServer`.
    public var touch: Bool?

    public init(path: String, directoriesOnly: Bool? = nil, includeHidden: Bool? = nil, touch: Bool? = nil) {
        self.path = path
        self.directoriesOnly = directoriesOnly
        self.includeHidden = includeHidden
        self.touch = touch
    }
}

/// What a path is. Decodes any string, so a newer server's kinds decode.
public struct FileKind: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let directory = FileKind(rawValue: "directory")
    public static let file = FileKind(rawValue: "file")
    /// A symlink: in a listing, any symlink; in `FileStat`, only one whose target is missing.
    public static let symlink = FileKind(rawValue: "symlink")
    /// A device, socket or FIFO.
    public static let other = FileKind(rawValue: "other")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// The answer to `stat`. A missing path is not an error: `exists` is false.
public struct FileStat: Codable, Sendable, Equatable {
    /// The physical path: `~` expanded, `.`, `..` and symlinks resolved. A missing tail is kept as
    /// given, under its deepest existing folder.
    public var resolved: String
    public var exists: Bool
    /// What `resolved` is, following symlinks; absent when it doesn't exist.
    public var kind: FileKind?
    /// The server's user can read it: list a folder (read and search), read a file.
    public var readable: Bool
    /// The server user's home, resolved.
    public var home: String
    /// `resolved` as `~` or `~/...`, when it is inside `home`.
    public var homeRelative: String?
    /// The nearest folder at or above `resolved` that holds a `.git` (a working tree's toplevel).
    public var repositoryToplevel: String?
    /// macOS asks for permission before the server may read inside it (~/Desktop, ~/Documents,
    /// ~/Downloads, iCloud Drive, cloud storage, another volume). Absent where there are no such prompts.
    public var protected: Bool?
    /// The server's user may not look the path up (a folder above it can't be searched, or macOS
    /// refused); `exists` and `kind` are then unknown and reported as false and absent.
    public var denied: Bool?
    /// The path is in a protected location and the server didn't look it up, so as not to cause a
    /// privacy prompt (the request didn't set `touch`). `exists`, `kind`, `readable` and
    /// `repositoryToplevel` are then unknown and reported as false and absent, `protected` is true,
    /// and `resolved` is only lexical: `~` expanded and `.` and `..` applied, symlinks not followed.
    /// Absent otherwise.
    public var accessUnknown: Bool?

    public init(resolved: String, exists: Bool, kind: FileKind? = nil, readable: Bool, home: String,
                homeRelative: String? = nil, repositoryToplevel: String? = nil, protected: Bool? = nil, denied: Bool? = nil,
                accessUnknown: Bool? = nil) {
        self.resolved = resolved
        self.exists = exists
        self.kind = kind
        self.readable = readable
        self.home = home
        self.homeRelative = homeRelative
        self.repositoryToplevel = repositoryToplevel
        self.protected = protected
        self.denied = denied
        self.accessUnknown = accessUnknown
    }
}

/// One entry of a `FileListing`.
public struct FileEntry: Codable, Sendable, Equatable {
    /// The entry's name in the folder, never a path.
    public var name: String
    /// What the entry itself is; a symlink is `symlink`.
    public var kind: FileKind
    /// For a symlink, what its target is; absent when the target is missing, can't be looked up,
    /// or is in a protected location (it is not looked up then, so no privacy prompt is caused).
    public var targetKind: FileKind?

    public init(name: String, kind: FileKind, targetKind: FileKind? = nil) {
        self.name = name
        self.kind = kind
        self.targetKind = targetKind
    }
}

/// The answer to `list`: the folder's entries in name order (`.` and `..` never), at most
/// `FilesService.maxListEntries`.
public struct FileListing: Codable, Sendable, Equatable {
    /// The folder listed, resolved as `FileStat.resolved`.
    public var resolved: String
    public var entries: [FileEntry]
    /// How many entries matched the filters, including any past the cap.
    public var totalCount: Int

    public init(resolved: String, entries: [FileEntry], totalCount: Int) {
        self.resolved = resolved
        self.entries = entries
        self.totalCount = totalCount
    }
}
