// CreateOnce.swift

import BelfryProtocol
import Foundation

/// Remembers creates by caller and `requestID` (issue 0226, `CreateRequestID`), in memory only
/// (a hand-off carries them over with `export()` and `restore(_:elapsed:)`, issue 0229), so
/// a create whose answer was lost can be repeated without starting a second terminal. A repeat of
/// an id the same caller used gets the first create's answer while it is remembered: for `window`
/// after it was made, and while it is among the newest `limit`. A repeat while the first is still
/// starting waits for it and gets the same answer, failure included; a failed create is then
/// forgotten, so the next repeat tries again, unless it threw `AnsweredThenFailed`. The first
/// create runs to the end even when its caller goes away, so its answer is there for the repeat.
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
        /// Set with `madeAt`, so a hand-off can carry it.
        var answer: (any Sendable)?
    }

    /// A remembered answer as an exec hand-off carries it to the next image (issue 0229). Holds
    /// the terminal's secrets: it only travels in the hand-off's unnamed file, and is never logged.
    /// `age` is how long ago the answer was made, by this table's own clock, when it was exported;
    /// the next image adds the time the hand-off took (see `restore(_:elapsed:)`), so neither
    /// image's wall clock matters. Exactly one of `terminal` and `batch` is set.
    public struct Remembered: Codable, Sendable, Equatable {
        public var caller: String
        public var requestID: String
        public var age: TimeInterval
        public var terminal: CreatedTerminal?
        public var batch: BatchCreateTerminalsResponse?

        public init(caller: String, requestID: String, age: TimeInterval, terminal: CreatedTerminal? = nil,
                    batch: BatchCreateTerminalsResponse? = nil) {
            self.caller = caller
            self.requestID = requestID
            self.age = age
            self.terminal = terminal
            self.batch = batch
        }

        fileprivate var kindAndAnswer: (kind: String, answer: any Sendable)? {
            switch (terminal, batch) {
            case (.some(let terminal), nil): (String(reflecting: CreatedTerminal.self), terminal)
            case (nil, .some(let batch)): (String(reflecting: BatchCreateTerminalsResponse.self), batch)
            default: nil
            }
        }
    }

    /// Thrown by a create that made its answer and then failed, as a terminal that joined a run
    /// that couldn't be stored (issue 0239): the first caller gets `error`, and the answer is
    /// remembered, so a repeat gets that terminal instead of starting a second one.
    public struct AnsweredThenFailed: Error {
        public let answer: any Sendable
        public let error: any Error

        public init(answer: any Sendable, error: any Error) {
            self.answer = answer
            self.error = error
        }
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
        guard let requestID else {
            do {
                return try await create()
            } catch let kept as AnsweredThenFailed {
                throw kept.error
            }
        }
        forgetExpired()
        let key = Key(kind: String(reflecting: Answer.self), caller: Self.callerKey(caller), requestID: requestID)
        if let entry = entries[key] {
            onRepeat?()
            do {
                return try Self.cast(await entry.task.value)
            } catch let kept as AnsweredThenFailed {
                return try Self.cast(kept.answer)
            }
        }
        makeRoom()
        serial += 1
        let mine = serial
        let task = Task<any Sendable, any Error> { try await create() }
        entries[key] = Entry(serial: mine, task: task)
        do {
            let answer = try await task.value
            if entries[key]?.serial == mine {
                entries[key]?.madeAt = now()
                entries[key]?.answer = answer
            }
            return try Self.cast(answer)
        } catch let kept as AnsweredThenFailed {
            if entries[key]?.serial == mine {
                entries[key]?.madeAt = now()
                entries[key]?.answer = kept.answer
            }
            throw kept.error
        } catch {
            if entries[key]?.serial == mine { entries[key] = nil }
            throw error
        }
    }

    /// The answers made and still remembered, oldest first, for a hand-off (issue 0229). Creates
    /// still starting are left out: the next image can't wait for them, so a repeat of one after
    /// the hand-off starts again (the host refuses creates while it hands off, so there are few).
    public func export() -> [Remembered] {
        forgetExpired()
        let current = now()
        return entries.compactMap { key, entry -> (Remembered, Date, UInt64)? in
            guard let madeAt = entry.madeAt, let answer = entry.answer else { return nil }
            var remembered = Remembered(caller: key.caller, requestID: key.requestID, age: max(0, current.timeIntervalSince(madeAt)))
            if let terminal = answer as? CreatedTerminal {
                remembered.terminal = terminal
            } else if let batch = answer as? BatchCreateTerminalsResponse {
                remembered.batch = batch
            } else {
                return nil
            }
            return (remembered, madeAt, entry.serial)
        }
        .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
        .map(\.0)
    }

    /// Remembers answers a previous image exported (issue 0229), each for what is left of its
    /// window: one made `age + elapsed` seconds ago expires `window` after it was made, as it would
    /// have without the hand-off. `elapsed` is the time between the export and now (negative counts
    /// as 0). An answer already remembered here, an expired one and one without exactly one answer
    /// are skipped; past `limit` the oldest are forgotten first. Returns how many it remembered.
    @discardableResult
    public func restore(_ remembered: [Remembered], elapsed: TimeInterval = 0) -> Int {
        forgetExpired()
        let current = now()
        let gap = max(0, elapsed)
        var restored = 0
        for item in remembered.sorted(by: { $0.age > $1.age }) {
            let age = max(0, item.age) + gap
            guard age < window, let (kind, answer) = item.kindAndAnswer else { continue }
            let key = Key(kind: kind, caller: item.caller, requestID: item.requestID)
            guard entries[key] == nil else { continue }
            makeRoom()
            serial += 1
            entries[key] = Entry(serial: serial, task: Task { answer }, madeAt: current.addingTimeInterval(-age), answer: answer)
            restored += 1
        }
        return restored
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
