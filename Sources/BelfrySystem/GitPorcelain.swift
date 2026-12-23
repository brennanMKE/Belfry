// GitPorcelain.swift

import BelfryProtocol
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// What `git status --porcelain=v2 --branch --show-stash -z` says, with each list capped.
public struct GitPorcelainStatus: Sendable, Equatable {
    public var branch: String?
    public var isDetached = false
    /// `(initial)` before the first commit.
    public var oid: String?
    public var ahead = 0
    public var behind = 0
    public var hasUpstream = false
    public var stashCount = 0
    public var conflicted = GitStatusList()
    public var staged = GitStatusList()
    public var unstaged = GitStatusList()
    public var untracked = GitStatusList()

    public init() {}
}

/// The room left in one snapshot for path text (`GitService.maxListBytes`), counted as the JSON
/// it becomes. Once an entry doesn't fit, nothing more is added anywhere, so every list sent is a
/// prefix of git's.
public struct GitListBudget: Sendable {
    public private(set) var remaining: Int

    public init(bytes: Int = GitService.maxListBytes) {
        remaining = bytes
    }

    mutating func spend(_ strings: String?...) -> Bool {
        let cost = strings.reduce(0) { $0 + ($1.map(Self.jsonCost) ?? 0) }
        guard cost <= remaining else {
            remaining = 0
            return false
        }
        remaining -= cost
        return true
    }

    static func jsonCost(_ string: String) -> Int {
        string.utf8.reduce(2) { cost, byte in
            cost + (byte < 0x20 ? 6 : byte == 0x22 || byte == 0x5C ? 2 : 1)
        }
    }
}

/// Parses porcelain v2 with `-z`: every record ends in NUL, paths are raw bytes (never quoted),
/// and a rename or copy record is followed by a second token holding the original path. Ported
/// from Batty's `GitStatusPorcelainParser`, on bytes, so a path holding a space, a newline, a
/// quote or invalid UTF-8 survives.
public enum GitPorcelainParser {
    public static func parse(_ output: Data, maxEntries: Int = GitService.maxListEntries,
                             budget: inout GitListBudget) -> GitPorcelainStatus {
        var result = GitPorcelainStatus()
        let tokens = output.split(separator: 0, omittingEmptySubsequences: true)
        var index = 0
        func add(_ entry: GitStatusEntry, to list: inout GitStatusList) {
            list.totalCount += 1
            guard list.entries.count < maxEntries, budget.spend(entry.path, entry.origPath) else { return }
            list.entries.append(entry)
        }
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            guard let first = token.first else { continue }
            switch first {
            case UInt8(ascii: "#"):
                header(text(token), into: &result)
            case UInt8(ascii: "1"):
                guard let fields = fields(token, count: 9), let xy = statusPair(fields[1]) else { continue }
                let path = text(fields[8])
                let staged = GitFingerprint.of(fields[6], fields[7]), indexed = GitFingerprint.of(fields[7])
                if let kind = kind(xy.0) { add(GitStatusEntry(path: path, kind: kind, fingerprint: staged), to: &result.staged) }
                if let kind = kind(xy.1) { add(GitStatusEntry(path: path, kind: kind, fingerprint: indexed), to: &result.unstaged) }
            case UInt8(ascii: "2"):
                let origin = index < tokens.count ? text(tokens[index]) : ""
                index += 1
                guard let fields = fields(token, count: 10), let xy = statusPair(fields[1]) else { continue }
                let path = text(fields[9])
                let staged = GitFingerprint.of(fields[6], fields[7]), indexed = GitFingerprint.of(fields[7])
                if let kind = kind(xy.0) {
                    add(GitStatusEntry(path: path, origPath: origin, kind: kind, fingerprint: staged), to: &result.staged)
                }
                if let kind = kind(xy.1) {
                    add(GitStatusEntry(path: path, origPath: origin, kind: kind, fingerprint: indexed), to: &result.unstaged)
                }
            case UInt8(ascii: "u"):
                guard let fields = fields(token, count: 11) else { continue }
                add(GitStatusEntry(path: text(fields[10]), kind: .unmerged, fingerprint: GitFingerprint.of(fields[7], fields[8], fields[9])),
                    to: &result.conflicted)
            case UInt8(ascii: "?"):
                guard token.count > 2, token[token.startIndex + 1] == 0x20 else { continue }
                add(GitStatusEntry(path: text(token.dropFirst(2)), kind: .untracked, fingerprint: GitFingerprint.of()),
                    to: &result.untracked)
            default:
                continue
            }
        }
        return result
    }

    private static func header(_ line: String, into result: inout GitPorcelainStatus) {
        if let value = line.dropPrefix("# branch.oid ") {
            result.oid = value
        } else if let value = line.dropPrefix("# branch.head ") {
            if value == "(detached)" { result.isDetached = true } else { result.branch = value }
        } else if line.hasPrefix("# branch.upstream ") {
            result.hasUpstream = true
        } else if let value = line.dropPrefix("# branch.ab ") {
            for part in value.split(separator: " ") {
                if part.hasPrefix("+"), let count = Int(part.dropFirst()) { result.ahead = count }
                if part.hasPrefix("-"), let count = Int(part.dropFirst()) { result.behind = count }
            }
        } else if let value = line.dropPrefix("# stash ") {
            result.stashCount = Int(value) ?? 0
        }
    }

    /// `count` space-separated fields, the last being the rest of the token (a path may hold
    /// spaces). Nil when there are fewer.
    private static func fields(_ token: Data.SubSequence, count: Int) -> [Data.SubSequence]? {
        var fields: [Data.SubSequence] = []
        var rest = token
        for _ in 0..<(count - 1) {
            guard let space = rest.firstIndex(of: 0x20) else { return nil }
            fields.append(rest[rest.startIndex..<space])
            rest = rest[rest.index(after: space)...]
        }
        fields.append(rest)
        return fields
    }

    private static func statusPair(_ field: Data.SubSequence) -> (UInt8, UInt8)? {
        guard field.count == 2 else { return nil }
        return (field[field.startIndex], field[field.startIndex + 1])
    }

    private static func kind(_ code: UInt8) -> GitEntryKind? {
        switch code {
        case UInt8(ascii: "A"): .added
        case UInt8(ascii: "M"), UInt8(ascii: "T"): .modified
        case UInt8(ascii: "D"): .deleted
        case UInt8(ascii: "R"): .renamed
        case UInt8(ascii: "C"): .copied
        case UInt8(ascii: "U"): .unmerged
        default: nil
        }
    }

    static func text(_ bytes: Data.SubSequence) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}

/// `GitStatusEntry.fingerprint`: FNV-1a (64 bits, 16 hex digits) over git's object ids for the
/// entry and, for the lists a working-tree file shows in, that file's `lstat`.
public enum GitFingerprint {
    static func of(_ parts: Data.SubSequence...) -> String {
        var hash = FNV()
        for part in parts { hash.add(part) }
        return hash.hex
    }

    /// Folds the working-tree file of each `unstaged`, `untracked` and `conflicted` entry into its
    /// fingerprint; `staged` is the index against HEAD and needs no file.
    public static func addWorkingTree(to status: inout GitPorcelainStatus, toplevel: String) {
        for keyPath in [\GitPorcelainStatus.unstaged, \.untracked, \.conflicted] {
            for index in status[keyPath: keyPath].entries.indices {
                let entry = status[keyPath: keyPath].entries[index]
                var hash = FNV()
                hash.add(Data((entry.fingerprint ?? "").utf8))
                hash.add(Data(fileState(toplevel + "/" + entry.path).utf8))
                status[keyPath: keyPath].entries[index].fingerprint = hash.hex
            }
        }
    }

    static func fileState(_ path: String) -> String {
        var info = stat()
        guard lstat(path, &info) == 0 else { return "-" }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        return "\(info.st_size) \(modified.tv_sec).\(modified.tv_nsec) \(info.st_ino)"
    }

    struct FNV {
        private var value: UInt64 = 0xcbf2_9ce4_8422_2325

        mutating func add<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
            for byte in bytes {
                value ^= UInt64(byte)
                value = value &* 0x0000_0100_0000_01B3
            }
            value ^= 0xFF
            value = value &* 0x0000_0100_0000_01B3
        }

        var hex: String {
            let digits = String(value, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }
    }
}

/// Parses `git worktree list --porcelain -z`: each attribute is a NUL-terminated token and an
/// empty token ends a record. Ported from Batty's `GitWorktreeListParser`, without its sorting:
/// worktrees stay in git's order, the main one first.
public enum GitWorktreeParser {
    /// `current` (a toplevel) marks its worktree; a bare entry is never current.
    public static func parse(_ output: Data, current: String, maxEntries: Int = GitService.maxListEntries,
                             budget: inout GitListBudget) -> [GitWorktree] {
        var worktrees: [GitWorktree] = []
        var entry: GitWorktree?
        func flush() {
            guard var finished = entry else { return }
            entry = nil
            finished.isCurrent = !finished.isBare && finished.path == current
            guard worktrees.count < maxEntries, budget.spend(finished.path, finished.lockReason, finished.pruneReason) else { return }
            worktrees.append(finished)
        }
        for token in output.split(separator: 0, omittingEmptySubsequences: false) {
            let line = GitPorcelainParser.text(token)
            if line.isEmpty {
                flush()
            } else if let path = line.dropPrefix("worktree ") {
                flush()
                entry = GitWorktree(path: path)
            } else if entry != nil {
                apply(line, to: &entry!)
            }
        }
        flush()
        return worktrees
    }

    private static func apply(_ line: String, to entry: inout GitWorktree) {
        if let sha = line.dropPrefix("HEAD ") {
            entry.headSHA = sha
        } else if let ref = line.dropPrefix("branch ") {
            entry.branch = ref.dropPrefix("refs/heads/") ?? ref
        } else if line == "detached" {
            entry.isDetached = true
        } else if line == "bare" {
            entry.isBare = true
        } else if line == "locked" {
            entry.isLocked = true
        } else if let reason = line.dropPrefix("locked ") {
            entry.isLocked = true
            entry.lockReason = reason
        } else if line == "prunable" {
            entry.isPrunable = true
        } else if let reason = line.dropPrefix("prunable ") {
            entry.isPrunable = true
            entry.pruneReason = reason
        }
    }
}

/// Which file system changes can change a repository's status: anything in the working tree,
/// but inside the git folders only `index`, `HEAD`, refs and the operation markers, and the other
/// worktrees' `HEAD`s, which the worktree list shows, and a submodule's `index`, `HEAD` and refs
/// under `modules/`. In a linked worktree's common folder only
/// what worktrees share counts (`HEAD`, refs); its `index` and markers are the main worktree's.
/// Everything else there (objects, logs, lock files, `FETCH_HEAD`) is ignored, so a scan's own
/// reads and a fetch don't cause rescans.
public struct GitWatchFilter: Sendable, Equatable {
    public var gitDirectory: String
    public var commonDirectory: String

    static let relevantNames: Set<String> = [
        "index", "HEAD", "packed-refs", "refs", "MERGE_HEAD", "CHERRY_PICK_HEAD", "rebase-merge", "rebase-apply",
    ]
    static let sharedNames: Set<String> = ["HEAD", "packed-refs", "refs"]

    public init(gitDirectory: String, commonDirectory: String) {
        self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory
    }

    public func isRelevant(_ path: String) -> Bool {
        if let inside = Self.relative(path, in: gitDirectory) {
            return Self.matches(inside, Self.relevantNames) || Self.isSubmoduleState(inside)
        }
        if let inside = Self.relative(path, in: commonDirectory) { return Self.matches(inside, Self.sharedNames) }
        return true
    }

    private static func relative(_ path: String, in folder: String) -> Substring? {
        if path == folder { return "" }
        return path.hasPrefix(folder + "/") ? path.dropFirst(folder.count + 1) : nil
    }

    /// A submodule's `index`, `HEAD` or refs, under `modules/` (nested ones too): they change the
    /// superproject's status of it.
    private static func isSubmoduleState(_ inside: Substring) -> Bool {
        let parts = inside.split(separator: "/")
        guard parts.first == "modules", !parts.contains("objects") else { return false }
        return parts.dropFirst(2).contains { relevantNames.contains(String($0)) }
    }

    private static func matches(_ inside: Substring, _ names: Set<String>) -> Bool {
        guard !inside.isEmpty else { return true }
        let parts = inside.split(separator: "/", omittingEmptySubsequences: false)
        if names.contains(String(parts[0])) { return true }
        return parts.count == 3 && parts[0] == "worktrees" && parts[2] == "HEAD"
    }
}

/// Where the server's git is. Belfry runs that binary directly, never `/usr/bin/git`: on a Mac
/// without Xcode or the Command Line Tools that shim opens an install dialog on the server's screen.
public enum GitExecutable {
    /// The git binary in the active developer folder (`xcode-select`'s link, else Xcode, else the
    /// Command Line Tools) on macOS; a system git elsewhere. Nil when there is none.
    public static func locate() -> String? {
        candidates().first { access($0, X_OK) == 0 }
    }

    static func candidates() -> [String] {
        #if os(macOS)
        let folders: [String]
        if let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") {
            folders = [link]
        } else {
            folders = ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]
        }
        return folders.map { $0 + "/usr/bin/git" }
        #else
        return ["/usr/bin/git", "/usr/local/bin/git", "/bin/git"]
        #endif
    }
}

extension String {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
