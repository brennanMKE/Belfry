// GitDiffRequest.swift

import BelfryProtocol
import BelfrySystem
import Foundation

extension GitDataService {
    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        guard open.topic == GitService.statusTopic,
              [GitService.Request.diff, GitService.Request.rescan].contains(request.name) else {
            throw DataError(code: .unknownRequest, message: "status requests: diff, rescan")
        }
        if request.name == GitService.Request.rescan { return try await rescan(on: open) }
        let params: GitDiffParams
        do {
            params = try (request.params ?? .object([:])).decode(GitDiffParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {file, staged?, origPath?}")
        }
        guard GitDiffParams.isRelativePath(params.file), params.origPath.map(GitDiffParams.isRelativePath) ?? true else {
            throw DataError(code: .badParams, message: "a file is relative to the repository and stays inside it")
        }
        guard let statusParams = try? (open.params ?? .object([:])).decode(GitStatusParams.self),
              let path = FilesService.expandedPath(statusParams.path, home: home) else {
            throw DataError(code: .badParams)
        }
        if await leftUntouched(path, statusParams) {
            throw DataError(code: .needsPermissionOnServer, message: Self.untouchedMessage)
        }
        let diff = try await scanner.diff(params, from: path)
        do {
            return try JSONValue(encoding: diff)
        } catch {
            throw DataError(code: .failed)
        }
    }
}

extension GitScanner {
    /// One file's diff in the working tree `path` is in. The file is checked to be inside the
    /// toplevel, with every folder on the way resolved, before git sees it, and goes after `--`
    /// with literal pathspecs. Every call shares one deadline.
    func diff(_ params: GitDiffParams, from path: String) async throws(DataError) -> GitDiff {
        guard let git = git() else { throw DataError(code: .failed, message: "git isn't installed on the server") }
        let deadline = ContinuousClock.now + timeout

        let toplevel: String
        switch await run(git, ["rev-parse", "--show-toplevel"], in: path, protectedPath: path, deadline: deadline) {
        case .interrupted: throw Self.interrupted
        case .failed(let update): throw Self.diffError(update)
        case .output(let output):
            toplevel = Self.singleLine(output)
            guard toplevel.hasPrefix("/") else { throw Self.diffError(.notARepository) }
        }
        let files = [params.file] + (params.origPath.map { [$0] } ?? [])
        guard files.allSatisfy({ Self.isInside(toplevel, $0) }) else {
            throw DataError(code: .badParams, message: "the file isn't inside the repository")
        }

        func execute(_ arguments: [String], limit: Int) async throws(DataError) -> CommandResult {
            switch await self.execute(git, ["--literal-pathspecs"] + arguments, in: toplevel, protectedPath: toplevel,
                                      deadline: deadline, stdoutLimit: limit) {
            case .interrupted: throw Self.interrupted
            case .failed(let update): throw Self.diffError(update)
            case .finished(let result): return result
            }
        }
        let options = ["--no-ext-diff", "--no-textconv", "--no-color"]

        var arguments = ["diff"] + options
        if params.staged { arguments.append("--cached") }
        if params.origPath != nil { arguments.append("-M") }
        let result = try await execute(arguments + ["--"] + files, limit: GitService.maxDiffBytes)
        guard result.outcome == .exited(0) || Self.isCapped(result) else {
            throw Self.diffError(failure(result, protectedPath: toplevel))
        }
        if params.staged || !result.stdout.isEmpty || params.origPath != nil {
            return Self.answer(result)
        }

        // No change against the index: an untracked file is shown against nothing.
        let listed = try await execute(["ls-files", "-z", "--cached", "--", params.file], limit: 64 << 10)
        guard listed.outcome == .exited(0) else { throw Self.diffError(failure(listed, protectedPath: toplevel)) }
        guard listed.stdout.isEmpty, listed.stdoutBytes == 0 else { return GitDiff(text: "") }
        var info = stat()
        guard lstat(toplevel + "/" + params.file, &info) == 0 else {
            throw DataError(code: .notFound, message: "the file isn't there")
        }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFLNK else {
            throw DataError(code: .badParams, message: "only a file has a diff")
        }
        let untracked = try await execute(["diff", "--no-index"] + options + ["--", "/dev/null", params.file],
                                          limit: GitService.maxDiffBytes)
        // --no-index exits 1 when the files differ, and also on errors, which print nothing.
        let differs = untracked.outcome == .exited(1) && untracked.stdoutBytes > 0
        guard untracked.outcome == .exited(0) || differs || Self.isCapped(untracked) else {
            throw Self.diffError(failure(untracked, protectedPath: toplevel))
        }
        return Self.answer(untracked)
    }

    static let interrupted = DataError(code: .failed, message: "the request was cancelled")

    static func isCapped(_ result: CommandResult) -> Bool {
        result.outcome == .outputCapped && result.stdoutTruncated
    }

    /// The text, cut at the last line end within the cap when git wrote more; binary when git
    /// printed a "Binary files ... differ" line (content lines always start with a marker).
    static func answer(_ result: CommandResult) -> GitDiff {
        var data = result.stdout.prefix(GitService.maxDiffBytes)
        let truncated = isCapped(result) || result.stdoutBytes > data.count
        if truncated, let end = data.lastIndex(of: UInt8(ascii: "\n")) {
            data = data[...end]
        }
        let text = String(decoding: data, as: UTF8.self)
        let binary = text.split(separator: "\n").contains { $0.hasPrefix("Binary files ") && $0.hasSuffix(" differ") }
        return binary ? GitDiff(text: nil, truncated: false, binary: true) : GitDiff(text: text, truncated: truncated)
    }

    /// Whether `relative`, already free of `..`, stays inside `toplevel` once the folders on its
    /// way are resolved. The last component isn't followed: git reads a symlink's target text.
    static func isInside(_ toplevel: String, _ relative: String) -> Bool {
        guard let root = realPath(toplevel) else { return false }
        var folder = ((toplevel + "/" + relative) as NSString).deletingLastPathComponent
        while true {
            if let resolved = realPath(folder) {
                return resolved == root || resolved.hasPrefix(root == "/" ? "/" : root + "/")
            }
            guard folder.count > toplevel.count else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    /// A status-style failure as a request error. git's own message may quote the file, so it
    /// isn't passed on.
    static func diffError(_ update: GitStatusUpdate) -> DataError {
        guard update.state == .scanFailed, let failure = update.failure else {
            return DataError(code: .notFound, message: "the path isn't in a git repository")
        }
        switch failure.code {
        case .needsPermissionOnServer: return DataError(code: .timedOut, message: permissionMessage)
        case .timedOut: return DataError(code: .timedOut, message: "git took longer than \(GitService.scanTimeoutSeconds) s")
        case .gitUnavailable: return DataError(code: .failed, message: failure.message)
        default: return DataError(code: .failed, message: "git diff failed")
        }
    }
}
