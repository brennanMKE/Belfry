// DataUpdateBuffer.swift

#if canImport(Security)
import BelfryProtocol
import Foundation
import Synchronization

/// What one subscription holds for a consumer that hasn't asked yet: the newest snapshot (newest
/// wins), and every events batch since the last delivery merged into one, so a slow consumer
/// never loses a batch without its records being counted in `dropped`. Batches discarded while
/// the channel was paused are counted into the next events payload's `dropped`.
///
/// Batches are merged as `DataEventBatch<JSONValue>`, so the client needs no record type; a batch
/// is decoded only when a second one arrives before the first was taken, and passed through as
/// received otherwise.
final class DataUpdateBuffer: Sendable {
    struct Payload: Sendable {
        let kind: BelfryDataKind
        let seq: UInt64
        let epoch: String
        fileprivate let body: Body

        /// The payload's JSON: as received, or the merged batch encoded.
        func json() throws -> Data {
            switch body {
            case .raw(let data): data
            case .merged(let batch): try BelfryJSON.encoder().encode(batch)
            }
        }
    }

    fileprivate enum Body: Sendable {
        case raw(Data)
        case merged(DataEventBatch<JSONValue>)
    }

    private struct State {
        var snapshot: Payload?
        var events: Payload?
        var waiters: [CheckedContinuation<Payload?, any Error>] = []
        /// Set once the producer finished: nil for a clean end.
        var finished: (any Error)??
        /// Set once the consumer stopped (cancelled, or a payload it couldn't use); nothing more
        /// is delivered.
        var stopped = false
        var onStop: (@Sendable () -> Void)?
        /// Records and `dropped` of events batches discarded while paused, for the next events update.
        var carried: UInt64 = 0

        /// The pending payload with the lower seq, so seq never goes backward.
        mutating func take() -> Payload? {
            switch (snapshot, events) {
            case (nil, nil): return nil
            case (let snapshot?, let events?) where events.seq < snapshot.seq:
                self.events = nil
                return events
            case (let snapshot?, _):
                self.snapshot = nil
                return snapshot
            case (nil, let events?):
                self.events = nil
                return events
            }
        }
    }

    /// Stops the buffer when released.
    final class Reader: Sendable {
        let buffer: DataUpdateBuffer

        init(_ buffer: DataUpdateBuffer) {
            self.buffer = buffer
        }

        deinit {
            buffer.stop()
        }
    }

    let maxMergedRecords: Int
    private let state = Mutex(State())

    init(maxMergedRecords: Int) {
        self.maxMergedRecords = maxMergedRecords
    }

    /// Called once when the consumer stops, to close the channel.
    func onStop(_ action: @escaping @Sendable () -> Void) {
        let stopped = state.withLock { state in
            if !state.stopped { state.onStop = action }
            return state.stopped
        }
        if stopped { action() }
    }

    /// Holds or hands over one payload; false when an events payload isn't a batch (the buffer
    /// has then finished with `BelfryDataError.undecodable`).
    func push(kind: BelfryDataKind, seq: UInt64, epoch: String, json: Data) -> Bool {
        var failure: (any Error)?
        let waiter: (CheckedContinuation<Payload?, any Error>, Payload)? = state.withLock { state in
            guard !state.stopped, state.finished == nil else { return nil }
            var payload = Payload(kind: kind, seq: seq, epoch: epoch, body: .raw(json))
            do {
                if kind == .events, state.carried > 0 {
                    var batch = try Self.batch(payload.body)
                    batch.dropped = Self.sum(batch.dropped, state.carried)
                    state.carried = 0
                    payload = Payload(kind: .events, seq: seq, epoch: epoch, body: .merged(batch))
                }
                if !state.waiters.isEmpty { return (state.waiters.removeFirst(), payload) }
                switch kind {
                case .snapshot:
                    state.snapshot = payload
                case .events:
                    guard let earlier = state.events else {
                        state.events = payload
                        return nil
                    }
                    var batch = try Self.batch(earlier.body)
                    batch.merge(try Self.batch(payload.body), maxRecords: maxMergedRecords)
                    state.events = Payload(kind: .events, seq: seq, epoch: epoch, body: .merged(batch))
                }
            } catch {
                failure = BelfryDataError.undecodable(String(describing: error))
                state.events = nil
            }
            return nil
        }
        if let (continuation, payload) = waiter { continuation.resume(returning: payload) }
        if let failure {
            finish(throwing: failure)
            return false
        }
        return true
    }

    /// Counts an events batch discarded while the channel was paused (its records plus its
    /// `dropped`) into the `dropped` of the next events payload pushed.
    func discard(_ json: Data) {
        guard let count = try? BelfryJSON.decoder().decode(BatchCount.self, from: json) else { return }
        state.withLock { state in
            guard !state.stopped, state.finished == nil else { return }
            state.carried = Self.sum(state.carried, Self.sum(count.dropped, count.records))
        }
    }

    /// A batch's `dropped` and number of records, without decoding the records.
    private struct BatchCount: Decodable {
        var dropped: UInt64 = 0
        var records: UInt64 = 0

        private enum CodingKeys: String, CodingKey { case dropped, records }
        private struct Skip: Decodable {
            init(from decoder: any Decoder) throws {}
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            dropped = try container.decodeIfPresent(UInt64.self, forKey: .dropped) ?? 0
            guard container.contains(.records), try !container.decodeNil(forKey: .records) else { return }
            var list = try container.nestedUnkeyedContainer(forKey: .records)
            if let count = list.count {
                records = UInt64(count)
                return
            }
            while !list.isAtEnd {
                _ = try list.decode(Skip.self)
                records += 1
            }
        }
    }

    private static func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (total, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : total
    }

    private static func batch(_ body: Body) throws -> DataEventBatch<JSONValue> {
        switch body {
        case .raw(let data): try BelfryJSON.decoder().decode(DataEventBatch<JSONValue>.self, from: data)
        case .merged(let batch): batch
        }
    }

    /// Ends the updates once the pending payloads are taken: cleanly for nil, with `error`
    /// otherwise. Only the first call counts.
    func finish(throwing error: (any Error)?) {
        let waiters = state.withLock { state -> [CheckedContinuation<Payload?, any Error>] in
            guard state.finished == nil else { return [] }
            // A waiter means nothing is pending, so the waiters take the error and later calls see the end.
            state.finished = .some(state.waiters.isEmpty ? error : nil)
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters {
            if let error { waiter.resume(throwing: error) } else { waiter.resume(returning: nil) }
        }
    }

    /// Drops what is pending, ends the updates and runs `onStop` (once).
    func stop() {
        let (waiters, action) = state.withLock { state -> ([CheckedContinuation<Payload?, any Error>], (@Sendable () -> Void)?) in
            guard !state.stopped else { return ([], nil) }
            state.stopped = true
            state.snapshot = nil
            state.events = nil
            defer {
                state.waiters.removeAll()
                state.onStop = nil
            }
            return (state.waiters, state.onStop)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
        action?()
    }

    /// The next payload, nil once the updates have ended cleanly or the task was cancelled
    /// (which stops the buffer); throws the error the producer finished with.
    func next() async throws -> Payload? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Payload?, any Error>) in
                let outcome: Result<Payload?, any Error>? = state.withLock { state in
                    if state.stopped { return .success(nil) }
                    if let payload = state.take() { return .success(payload) }
                    if let finished = state.finished {
                        // The error is thrown once; later calls see the end.
                        state.finished = .some(nil)
                        return finished.map { .failure($0) } ?? .success(nil)
                    }
                    state.waiters.append(continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            stop()
        }
    }
}
#endif
