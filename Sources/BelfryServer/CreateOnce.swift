// CreateOnce.swift

import BelfryProtocol
import Foundation

/// Remembers creates by caller and `requestID` (issue 0226, `CreateRequestID`), in memory only, so
/// a create whose answer was lost can be repeated without starting a second terminal. A repeat of
/// an id the same caller used gets the first create's answer while it is remembered: for `window`
/// after it was made, and while it is among the newest `limit`. A repeat while the first is still
/// starting waits for it and gets the same answer, failure included; a failed create is then
/// forgotten, so the next repeat tries again. The first create runs to the end even when its
/// caller goes away, so its answer is there for the repeat.
public actor CreateOnce {
    private struct Key: Hashable {
        var kind: String
        var caller: String
        var requestID: String
    }

    private struct Entry {
        let serial: UInt64
        let task: Task<any Sendable, any Error>
        var madeAt: Date?
    }

    public nonisolated let limit: Int
    public nonisolated let window: TimeInterval
    private let now: @Sendable () -> Date
    private let onRepeat: (@Sendable () -> Void)?
    private var entries: [Key: Entry] = [:]
    private var serial: UInt64 = 0

    public init(limit: Int = CreateRequestID.maxRemembered, window: TimeInterval = CreateRequestID.window,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(limit: limit, window: window, now: now, onRepeat: nil)
    }

    /// `onRepeat` runs when a repeat finds its create, before it waits for it: tests use it to know
    /// a repeat is waiting.
    init(limit: Int = CreateRequestID.maxRemembered, window: TimeInterval = CreateRequestID.window,
         now: @escaping @Sendable () -> Date = { Date() }, onRepeat: (@Sendable () -> Void)?) {
        self.limit = max(1, limit)
        self.window = window
        self.now = now
        self.onRepeat = onRepeat
    }

    /// How many answers are remembered or being made.
    public var count: Int { entries.count }

    /// `create`'s answer, or the answer to an earlier create of `requestID` by `caller` with the
    /// same kind of answer (a terminal, a batch). Without a `requestID`, just `create`.
    public func run<Answer: Sendable>(caller: ClientIdentity, requestID: String?,
                                      _ create: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
        guard let requestID else { return try await create() }
        forgetExpired()
        let key = Key(kind: String(reflecting: Answer.self), caller: Self.callerKey(caller), requestID: requestID)
        if let entry = entries[key] {
            onRepeat?()
            return try Self.cast(await entry.task.value)
        }
        makeRoom()
        serial += 1
        let mine = serial
        let task = Task<any Sendable, any Error> { try await create() }
        entries[key] = Entry(serial: mine, task: task)
        do {
            let answer = try await task.value
            if entries[key]?.serial == mine { entries[key]?.madeAt = now() }
            return try Self.cast(answer)
        } catch {
            if entries[key]?.serial == mine { entries[key] = nil }
            throw error
        }
    }

    /// A device by its key hash, a local client by its name: the two never meet.
    static func callerKey(_ caller: ClientIdentity) -> String {
        if let keyHash = caller.keyHash { return "device:" + keyHash }
        return "local:" + (caller.localClient ?? caller.deviceName)
    }

    private static func cast<Answer>(_ value: any Sendable) throws -> Answer {
        guard let answer = value as? Answer else { throw PTYProviderError.conflict("a remembered create has another kind of answer") }
        return answer
    }

    private func forgetExpired() {
        let cutoff = now().addingTimeInterval(-window)
        entries = entries.filter { _, entry in entry.madeAt.map { $0 > cutoff } ?? true }
    }

    /// Forgets the oldest answers until there is room for one more; creates still starting are kept.
    private func makeRoom() {
        while entries.count >= limit {
            let made = entries.compactMap { key, entry in entry.madeAt.map { (key: key, at: $0, serial: entry.serial) } }
            guard let oldest = made.min(by: { ($0.at, $0.serial) < ($1.at, $1.serial) }) else { return }
            entries[oldest.key] = nil
        }
    }
}
