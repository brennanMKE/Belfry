// FilesDataService.swift

import BelfryProtocol
import BelfrySystem
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// `files/1` (see `FilesService`): `stat` and `list` requests on a request-only `paths`
/// subscription, read by a `FileReader` on a GCD thread rather than the serving path, so a
/// privacy prompt on the server can hold a read but never the hub. A read that misses the
/// deadline is abandoned (it still counts against `maxConcurrentReads` until it returns) and the
/// request fails `timedOut`. A path in a protected location never reaches the reader unless the
/// request sets `touch`: `stat` answers `accessUnknown` and `list` fails `needsPermissionOnServer`.
/// A path whose text is protected is answered at once (`ProtectedLocations.mayPromptBeforeLookup`);
/// any other is first walked with symlinks followed (`mayPromptOnLookup`) inside its read, since
/// that walk touches the disk. A place in `known`, where a list or git already read, needs no
/// `touch`. Offered only to controlOwn. Paths are never logged.
public final class FilesDataService: DataService {
    public let name = DataServiceName.files
    public let version = FilesService.version
    private let reader: any FileReader
    private let lookup: LookupFileSystem
    private let known: KnownAccess?
    private let clock: any DataClock
    private let deadline: Duration
    private let maxConcurrentReads: Int
    private let inFlight = Mutex(0)
    /// Called after a read returns and gives back its slot, even one abandoned at its deadline.
    private let readFinished: (@Sendable () -> Void)?

    public convenience init(reader: any FileReader, known: KnownAccess? = nil, clock: any DataClock = ContinuousDataClock(),
                            deadline: Duration = .seconds(FilesService.deadlineSeconds),
                            maxConcurrentReads: Int = FilesService.maxConcurrentReads) {
        self.init(reader: reader, known: known, clock: clock, deadline: deadline, maxConcurrentReads: maxConcurrentReads, readFinished: nil)
    }

    init(reader: any FileReader, lookup: LookupFileSystem = .system, known: KnownAccess? = nil, clock: any DataClock,
         deadline: Duration = .seconds(FilesService.deadlineSeconds), maxConcurrentReads: Int = FilesService.maxConcurrentReads,
         readFinished: (@Sendable () -> Void)?) {
        self.reader = reader
        self.lookup = lookup
        self.known = known
        self.clock = clock
        self.deadline = deadline
        self.maxConcurrentReads = maxConcurrentReads
        self.readFinished = readFinished
    }

    public var features: [String] { known == nil ? [] : [ServerCapability.pathsJudgesAccess] }

    /// Reads in flight, including abandoned ones.
    public var readsInFlight: Int { inFlight.withLock { $0 } }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == FilesService.topic else {
            throw DataError(code: .unknownRequest, message: "files/1 has one topic: paths")
        }
        if let params = open.params, params != .null, params != .object([:]) {
            throw DataError(code: .badParams, message: "paths takes no params")
        }
        return .requestsOnly(DataOpened(service: name, version: version))
    }

    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        let reader = self.reader
        let lookup = self.lookup
        let known = self.known
        let value: any Encodable & Sendable
        switch request.name {
        case FilesService.Request.stat:
            let params: FileStatParams = try Self.decode(request.params, "params are {path}")
            let path = try expanded(params.path)
            let untouched = untouched(path)
            if params.touch == true {
                value = try await read { .success(reader.stat(path)) }
            } else if ProtectedLocations.mayPromptBeforeLookup(path, homes: reader.homes, known: known) {
                value = untouched
            } else {
                value = try await read {
                    .success(ProtectedLocations.mayPromptOnLookup(path, homes: reader.homes, fileSystem: lookup, known: known) ? untouched : reader.stat(path))
                }
            }
        case FilesService.Request.list:
            let params: FileListParams = try Self.decode(request.params, "params are {path, directoriesOnly?, includeHidden?}")
            let path = try expanded(params.path)
            if params.touch != true, ProtectedLocations.mayPromptBeforeLookup(path, homes: reader.homes, known: known) {
                throw DataError(code: .needsPermissionOnServer, message: Self.protectedMessage)
            }
            let walk = params.touch != true
            let directoriesOnly = params.directoriesOnly ?? false
            let includeHidden = params.includeHidden ?? false
            value = try await read { () -> Result<FileListing, DataError> in
                if walk, ProtectedLocations.mayPromptOnLookup(path, homes: reader.homes, fileSystem: lookup, known: known) {
                    return .failure(DataError(code: .needsPermissionOnServer, message: Self.protectedMessage))
                }
                do throws(FileReadError) {
                    let listing = try reader.list(path, directoriesOnly: directoriesOnly, includeHidden: includeHidden,
                                                  limit: FilesService.maxListEntries)
                    known?.didRead(listing.resolved, homes: reader.homes)
                    return .success(listing)
                } catch {
                    if error == .notPermitted { known?.wasRefused(LocalFileReader.resolve(path).resolved, homes: reader.homes) }
                    return .failure(Self.dataError(error))
                }
            }
        default:
            throw DataError(code: .unknownRequest, message: "files/1 requests: stat, list")
        }
        do {
            return try JSONValue(encoding: value)
        } catch {
            throw DataError(code: .failed)
        }
    }

    private func expanded(_ path: String) throws(DataError) -> String {
        guard let expanded = FilesService.expandedPath(path, home: reader.home) else {
            throw DataError(code: .badParams, message: "a path is absolute or starts with ~/, at most \(FilesService.maxPathBytes) bytes")
        }
        return expanded
    }

    /// The answer for a protected path left untouched: what its text alone says, symlinks unresolved.
    private func untouched(_ path: String) -> FileStat {
        let resolved = FilesService.normalizedPath(path)
        let home = reader.home
        var homeRelative: String?
        if home != "/" {
            if resolved == home {
                homeRelative = "~"
            } else if resolved.hasPrefix(home + "/") {
                homeRelative = "~" + resolved.dropFirst(home.count)
            }
        }
        return FileStat(resolved: resolved, exists: false, readable: false, home: home, homeRelative: homeRelative,
                        protected: true, accessUnknown: true)
    }

    static let protectedMessage = "macOS guards this folder with a privacy prompt; ask with touch to let the server look, which may show the prompt on its screen"

    /// Runs `work` on a GCD thread and waits for it until the deadline.
    private func read<Value: Sendable>(_ work: @escaping @Sendable () -> Result<Value, DataError>) async throws(DataError) -> Value {
        let admitted = inFlight.withLock { count in
            guard count < maxConcurrentReads else { return false }
            count += 1
            return true
        }
        guard admitted else {
            throw DataError(code: .limit, message: "the server is still waiting on earlier file reads; try again later", reason: DataErrorReason.readsBusy)
        }
        let started = clock.now
        let race = ReadRace<Value>()
        let clock = self.clock
        let due = started + deadline
        let outcome: Result<Value, DataError>? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard race.start(continuation) else {
                    self.inFlight.withLock { $0 -= 1 }
                    self.readFinished?()
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = work()
                    self.inFlight.withLock { $0 -= 1 }
                    self.readFinished?()
                    race.finish(result)
                }
                race.setTimer(Task {
                    guard (try? await clock.sleep(until: due)) != nil else { return }
                    race.finish(nil)
                })
            }
        } onCancel: {
            race.finish(nil)
        }
        if Task.isCancelled, outcome == nil {
            throw DataError(code: .failed, message: "the request was cancelled")
        }
        guard let outcome else {
            Self.logger.notice("files/1 read missed its deadline of \(self.deadline, privacy: .public)")
            throw DataError(code: .timedOut, message: "the server didn't answer in time; macOS may be asking for permission on its screen")
        }
        return try outcome.get()
    }

    private static func decode<Params: Decodable>(_ params: JSONValue?, _ message: String) throws(DataError) -> Params {
        do {
            return try (params ?? .object([:])).decode(Params.self)
        } catch {
            throw DataError(code: .badParams, message: message)
        }
    }

    private static func dataError(_ error: FileReadError) -> DataError {
        switch error {
        case .notFound: DataError(code: .notFound, message: "no such folder")
        case .notADirectory: DataError(code: .notFound, message: "not a folder")
        case .permissionDenied, .notPermitted: DataError(code: .notPermitted, message: "the server's user may not read this folder")
        case .failed(let code):
            failed(code)
        }
    }

    private static func failed(_ code: Int32) -> DataError {
        logger.error("files/1 list failed: errno \(code, privacy: .public)")
        return DataError(code: .failed, message: "the folder can't be read")
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}

/// The first of a read, its deadline and cancelling the request to finish resumes the waiting
/// request; the rest are ignored, and the timer is cancelled.
private final class ReadRace<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Result<Value, DataError>?, Never>?
        var timer: Task<Void, Never>?
        var done = false
    }

    private let state = Mutex(State())

    /// False, having resumed `continuation` with nil, when the request was already cancelled.
    func start(_ continuation: CheckedContinuation<Result<Value, DataError>?, Never>) -> Bool {
        let started = state.withLock { state in
            if state.done { return false }
            state.continuation = continuation
            return true
        }
        if !started { continuation.resume(returning: nil) }
        return started
    }

    func setTimer(_ timer: Task<Void, Never>) {
        let cancel = state.withLock { state in
            if state.done { return true }
            state.timer = timer
            return false
        }
        if cancel { timer.cancel() }
    }

    func finish(_ outcome: Result<Value, DataError>?) {
        let (continuation, timer) = state.withLock { state -> (CheckedContinuation<Result<Value, DataError>?, Never>?, Task<Void, Never>?) in
            guard !state.done else { return (nil, nil) }
            state.done = true
            defer { state.continuation = nil; state.timer = nil }
            return (state.continuation, state.timer)
        }
        timer?.cancel()
        continuation?.resume(returning: outcome)
    }
}
