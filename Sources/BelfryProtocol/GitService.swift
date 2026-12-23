// GitService.swift

import Foundation

/// `git/1`: a repository's status on the server, as the server's user.
///
/// Open `{service: "git", version: 1, topic: "status", params: {path, touch?}}`. `path` follows
/// `FilesService.expandedPath(_:home:)`: absolute or starting with `~`, at most
/// `FilesService.maxPathBytes`. It may be any folder inside a working tree; subscriptions whose
/// paths share a toplevel share one scanner. A path in a protected location, judged from its text
/// as `files/1` does, runs no git unless `touch` is set: its one update is `scanFailed` with
/// `needsPermissionOnServer` and `accessUnknown`, and `diff` on it fails `needsPermissionOnServer`.
///
/// Each snapshot is a `GitStatusUpdate`, sent when the state changes: `loading` first, then
/// `notARepository`, `scanFailed` with a `GitScanFailure`, or `snapshot` with a
/// `GitRepositoryStatus`. The server watches the working tree and its git folders (a linked
/// worktree's own and the shared one, a submodule's in its superproject) and rescans after a change has been
/// quiet for `debounceMilliseconds`, or `maxDebounceMilliseconds` after the first change of a burst
/// that doesn't go quiet, with scans of one repository started at least
/// max(`minimumScanSpacingSeconds`, twice the last scan's duration) apart. A scan is killed after
/// `scanTimeoutSeconds`; at most `maxConcurrentScans` run at once on a server. Every git call
/// uses `--no-optional-locks`, so a scan never takes `index.lock`.
///
/// Lists keep git's order and hold at most `maxListEntries` entries each, and together at most
/// `maxListBytes` of path text; `totalCount` always counts every entry. Paths are relative to
/// `GitRepositoryStatus.toplevel`. Each entry's `fingerprint` changes when its diff may have, so a
/// file that changes again while listed still sends an update; a client showing its diff fetches
/// it again when the fingerprint differs.
///
/// A `status` subscription carries two requests. `rescan`, without params, answers `{}` and asks
/// for a scan now (a toplevel lookup while the path isn't in a repository), still held to the
/// spacing and the server's scan slots; its result is sent as an update even when it equals the
/// last one. A server that has it lists `ServerCapability.gitRescan`; on a protected path left
/// untouched it fails `needsPermissionOnServer`.
///
/// `diff` with `GitDiffParams` answers `GitDiff`:
/// one file's unified diff, as `git diff` prints it, at most `maxDiffBytes`. The file is relative
/// to the subscription's toplevel and must stay inside it (no `..`, no `.git`, no symlinked folder
/// leading out). git runs with `--literal-pathspecs --no-ext-diff --no-textconv --no-color`, the
/// file after `--`, within `scanTimeoutSeconds`. Errors: `badParams` (the file breaks the rules),
/// `notFound` (the path isn't in a repository, or an untracked file is gone), `timedOut` (git was
/// killed at the deadline, or macOS is asking for permission on the server's screen) and `failed`
/// (no git, or git failed).
///
/// Offered only to devices with controlOwn.
public enum GitService {
    public static let version = 1
    public static let statusTopic = "status"

    /// Requests on a `status` subscription.
    public enum Request {
        /// `GitDiffParams`; answers `GitDiff`.
        public static let diff = "diff"
        /// No params; answers `{}`. See `ServerCapability.gitRescan`.
        public static let rescan = "rescan"
    }

    /// The most diff text a `diff` answer carries, in bytes; past it the text is cut at a line end
    /// and `truncated` is set.
    public static let maxDiffBytes = 256 << 10

    public static let maxListEntries = 2_000
    /// The most path text, in UTF-8 bytes, all of one snapshot's lists and worktrees carry.
    public static let maxListBytes = 1 << 20
    /// The most `git status` output read; past it the scan fails `outputTooLarge`.
    public static let maxPorcelainBytes = 16 << 20
    public static let debounceMilliseconds = 400
    /// The longest changes that never go quiet defer a scan, from the first of them.
    public static let maxDebounceMilliseconds = 1_000
    public static let minimumScanSpacingSeconds = 1
    public static let scanTimeoutSeconds = 10
    public static let maxConcurrentScans = 4
}

/// The params of a `status` subscription.
public struct GitStatusParams: Codable, Sendable, Equatable {
    /// Absolute, or starting with `~`; a folder in a working tree.
    public var path: String
    /// Run git even when the path is in a protected location, which may show macOS's privacy
    /// prompt on the server's screen. Default false: such a path answers `scanFailed` with
    /// `needsPermissionOnServer` and `accessUnknown` without running git, and `diff` fails
    /// `needsPermissionOnServer`.
    public var touch: Bool?

    public init(path: String, touch: Bool? = nil) {
        self.path = path
        self.touch = touch
    }
}

/// The params of a `diff` request.
public struct GitDiffParams: Codable, Sendable, Equatable {
    /// Relative to the toplevel, as a status list has it: no leading `/`, no empty, `.`, `..` or
    /// `.git` component, at most `FilesService.maxPathBytes`, no NUL.
    public var file: String
    /// The index against HEAD (`git diff --cached`). Otherwise the working tree against the index,
    /// or, for an untracked file, the file against nothing. Absent means false.
    public var staged: Bool
    /// For a renamed or copied entry, the path it came from, so git pairs the two; same rules.
    public var origPath: String?

    public init(file: String, staged: Bool = false, origPath: String? = nil) {
        self.file = file
        self.staged = staged
        self.origPath = origPath
    }

    private enum CodingKeys: String, CodingKey { case file, staged, origPath }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        file = try container.decode(String.self, forKey: .file)
        staged = try container.decodeIfPresent(Bool.self, forKey: .staged) ?? false
        origPath = try container.decodeIfPresent(String.self, forKey: .origPath)
    }

    /// Whether `path` is a repository-relative path `diff` accepts.
    public static func isRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= FilesService.maxPathBytes, !path.utf8.contains(0) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component != "." && component != ".." && component.lowercased() != ".git"
        }
    }
}

/// The answer to `diff`.
public struct GitDiff: Codable, Sendable, Equatable {
    /// git's unified diff, UTF-8 with U+FFFD for bad bytes; empty when the file has no change in
    /// that view. Absent for a binary file.
    public var text: String?
    /// The text stopped at `GitService.maxDiffBytes`, at the end of a line.
    public var truncated: Bool
    /// git found the file binary and printed no lines for it.
    public var binary: Bool

    public init(text: String?, truncated: Bool = false, binary: Bool = false) {
        self.text = text
        self.truncated = truncated
        self.binary = binary
    }

    private enum CodingKeys: String, CodingKey { case text, truncated, binary }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        binary = try container.decodeIfPresent(Bool.self, forKey: .binary) ?? false
    }
}

/// Decodes any string, so a newer server's states decode.
public struct GitStatusState: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// The first scan hasn't finished.
    public static let loading = GitStatusState(rawValue: "loading")
    /// The path is missing, not a folder, or not inside a working tree.
    public static let notARepository = GitStatusState(rawValue: "notARepository")
    /// `failure` says why.
    public static let scanFailed = GitStatusState(rawValue: "scanFailed")
    /// `status` holds the repository's status.
    public static let snapshot = GitStatusState(rawValue: "snapshot")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Why a scan failed. Decodes any string.
public struct GitScanFailureCode: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// The server has no git: on macOS, no Xcode or Command Line Tools (Belfry never runs
    /// `/usr/bin/git`'s install dialog).
    public static let gitUnavailable = GitScanFailureCode(rawValue: "gitUnavailable")
    /// The folder is one macOS guards with a privacy prompt, and the server's user may not read
    /// it yet: the prompt is on the server's screen, or was refused.
    public static let needsPermissionOnServer = GitScanFailureCode(rawValue: "needsPermissionOnServer")
    /// The scan was killed after `GitService.scanTimeoutSeconds`.
    public static let timedOut = GitScanFailureCode(rawValue: "timedOut")
    /// `git status` wrote more than `GitService.maxPorcelainBytes`.
    public static let outputTooLarge = GitScanFailureCode(rawValue: "outputTooLarge")
    /// git failed; `message` has its first error line.
    public static let failed = GitScanFailureCode(rawValue: "failed")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

public struct GitScanFailure: Codable, Sendable, Equatable {
    public var code: GitScanFailureCode
    /// For people, not programs; may quote git.
    public var message: String?
    /// With `needsPermissionOnServer`: git wasn't run, because the path is in a protected location
    /// and the subscription didn't set `touch`; whether the server may read it is unknown. Absent
    /// when git ran and was refused or held by the prompt.
    public var accessUnknown: Bool?

    public init(code: GitScanFailureCode, message: String? = nil, accessUnknown: Bool? = nil) {
        self.code = code
        self.message = message
        self.accessUnknown = accessUnknown
    }
}

/// One `status` snapshot.
public struct GitStatusUpdate: Codable, Sendable, Equatable {
    public var state: GitStatusState
    /// With `scanFailed`.
    public var failure: GitScanFailure?
    /// With `snapshot`.
    public var status: GitRepositoryStatus?

    public init(state: GitStatusState, failure: GitScanFailure? = nil, status: GitRepositoryStatus? = nil) {
        self.state = state
        self.failure = failure
        self.status = status
    }

    public static let loading = GitStatusUpdate(state: .loading)
    public static let notARepository = GitStatusUpdate(state: .notARepository)

    public static func scanFailed(_ code: GitScanFailureCode, _ message: String? = nil) -> GitStatusUpdate {
        GitStatusUpdate(state: .scanFailed, failure: GitScanFailure(code: code, message: message))
    }
}

/// An operation in progress, from git's marker files. Decodes any string.
public struct GitOperation: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let none = GitOperation(rawValue: "none")
    public static let rebase = GitOperation(rawValue: "rebase")
    public static let merge = GitOperation(rawValue: "merge")
    public static let cherryPick = GitOperation(rawValue: "cherryPick")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// What happened to a file, from porcelain v2's X and Y letters (`T` is `modified`). Decodes any
/// string.
public struct GitEntryKind: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let added = GitEntryKind(rawValue: "added")
    public static let modified = GitEntryKind(rawValue: "modified")
    public static let deleted = GitEntryKind(rawValue: "deleted")
    public static let renamed = GitEntryKind(rawValue: "renamed")
    public static let copied = GitEntryKind(rawValue: "copied")
    public static let unmerged = GitEntryKind(rawValue: "unmerged")
    public static let untracked = GitEntryKind(rawValue: "untracked")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// One file in a list. A path that isn't valid UTF-8 is repaired with U+FFFD.
public struct GitStatusEntry: Codable, Sendable, Hashable {
    /// Relative to the toplevel. An untracked folder ends in `/`.
    public var path: String
    /// The path it was renamed or copied from.
    public var origPath: String?
    public var kind: GitEntryKind
    /// Changes when what this entry's diff shows may have changed, so a client showing it can
    /// fetch it again; a rescan that changes only a fingerprint is sent like any other change.
    /// Made from git's object ids for the file (HEAD and index; the stages for a conflict) and,
    /// outside `staged`, the working-tree file's size, modification time and inode. Opaque: compare
    /// it for equality only. Absent from servers before it (#0235).
    public var fingerprint: String?

    public init(path: String, origPath: String? = nil, kind: GitEntryKind, fingerprint: String? = nil) {
        self.path = path
        self.origPath = origPath
        self.kind = kind
        self.fingerprint = fingerprint
    }
}

public struct GitStatusList: Codable, Sendable, Equatable {
    /// In git's order, at most `GitService.maxListEntries`.
    public var entries: [GitStatusEntry]
    /// Every entry, including those not sent.
    public var totalCount: Int

    public init(entries: [GitStatusEntry] = [], totalCount: Int? = nil) {
        self.entries = entries
        self.totalCount = totalCount ?? entries.count
    }
}

/// One worktree from `git worktree list`, in git's order (the main worktree first).
public struct GitWorktree: Codable, Sendable, Equatable {
    public var path: String
    public var headSHA: String?
    /// Without `refs/heads/`.
    public var branch: String?
    public var isDetached: Bool
    public var isBare: Bool
    public var isLocked: Bool
    public var lockReason: String?
    public var isPrunable: Bool
    public var pruneReason: String?
    /// The worktree this status is of.
    public var isCurrent: Bool

    public init(path: String, headSHA: String? = nil, branch: String? = nil, isDetached: Bool = false, isBare: Bool = false,
                isLocked: Bool = false, lockReason: String? = nil, isPrunable: Bool = false, pruneReason: String? = nil,
                isCurrent: Bool = false) {
        self.path = path
        self.headSHA = headSHA
        self.branch = branch
        self.isDetached = isDetached
        self.isBare = isBare
        self.isLocked = isLocked
        self.lockReason = lockReason
        self.isPrunable = isPrunable
        self.pruneReason = pruneReason
        self.isCurrent = isCurrent
    }
}

/// A repository's status, as Batty's Git Status view shows it.
public struct GitRepositoryStatus: Codable, Sendable, Equatable {
    /// The toplevel's last path component.
    public var repoName: String
    /// The working tree's root (`git rev-parse --show-toplevel`); every path is relative to it.
    public var toplevel: String
    /// Absent when HEAD is detached.
    public var branch: String?
    /// The full commit id, when HEAD is detached.
    public var detachedSHA: String?
    public var ahead: Int
    public var behind: Int
    public var hasUpstream: Bool
    public var stashCount: Int
    public var operation: GitOperation
    /// This is a linked worktree.
    public var isWorktree: Bool
    /// The superproject's folder name, when this is a submodule.
    public var submoduleParentName: String?
    public var conflicted: GitStatusList
    public var staged: GitStatusList
    public var unstaged: GitStatusList
    public var untracked: GitStatusList
    public var worktrees: [GitWorktree]
    public var scannedAt: Date

    public init(repoName: String, toplevel: String, branch: String? = nil, detachedSHA: String? = nil, ahead: Int = 0,
                behind: Int = 0, hasUpstream: Bool = false, stashCount: Int = 0, operation: GitOperation = .none,
                isWorktree: Bool = false, submoduleParentName: String? = nil, conflicted: GitStatusList = GitStatusList(),
                staged: GitStatusList = GitStatusList(), unstaged: GitStatusList = GitStatusList(),
                untracked: GitStatusList = GitStatusList(), worktrees: [GitWorktree] = [], scannedAt: Date) {
        self.repoName = repoName
        self.toplevel = toplevel
        self.branch = branch
        self.detachedSHA = detachedSHA
        self.ahead = ahead
        self.behind = behind
        self.hasUpstream = hasUpstream
        self.stashCount = stashCount
        self.operation = operation
        self.isWorktree = isWorktree
        self.submoduleParentName = submoduleParentName
        self.conflicted = conflicted
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
        self.worktrees = worktrees
        self.scannedAt = scannedAt
    }
}
