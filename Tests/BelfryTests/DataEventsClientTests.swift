// DataEventsClientTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryProtocol
import Foundation
import Testing

/// How a subscription buffers for a consumer that falls behind: events batches merge, snapshots
/// keep the newest. The hub serves no events yet (0055), so these drive the client through
/// `FakeDataSocket`; a request answered after the frames shows they have all been read.
@Suite(.timeLimit(.minutes(1))) struct DataEventsClientTests {
    struct Line: Codable, Sendable, Equatable {
        var n: Int
    }

    typealias Batch = DataEventBatch<Line>

    let hello = DataHello(epoch: "e1", capabilities: ["logs/1"], limits: .standard)

    func connect() async throws -> (FakeDataSocket, BelfryDataConnection) {
        let socket = FakeDataSocket()
        let core = DataConnectionCore(socket: socket)
        try socket.push(.hello(hello))
        let hello = try await core.start()
        return (socket, BelfryDataConnection(hello: hello, core: core, owner: socket))
    }

    func open<Value: Sendable>(_ socket: FakeDataSocket, _ subscribing: @escaping @Sendable () async throws -> BelfryDataSubscription<Value>)
        async throws -> BelfryDataSubscription<Value> {
        async let subscription = subscribing()
        guard case .open(let channel, _) = try await socket.sent() else { throw Unexpected() }
        try socket.push(.opened(channel: channel, DataOpened(service: "logs", version: 1)))
        return try await subscription
    }

    struct Unexpected: Error {}

    let logs = DataOpen(service: "logs", version: 1, topic: "stream")

    /// Returns once every frame pushed before it has been read.
    func barrier<Value>(_ subscription: BelfryDataSubscription<Value>, _ socket: FakeDataSocket) async throws {
        async let answer = subscription.request(DataRequest(name: "sync"))
        guard case .request(let channel, let id, _) = try await socket.sent() else { throw Unexpected() }
        try socket.push(.response(channel: channel, requestID: id, .ok(.null)))
        _ = try await answer
    }

    /// `count` batches from `seq`, `size` records each numbered on from `first`, each saying the
    /// server dropped `dropped`.
    func push(_ socket: FakeDataSocket, channel: UInt32, seq: UInt64, count: Int, size: Int, first: Int,
              dropped: UInt64 = 0) throws {
        for i in 0..<count {
            let records = (0..<size).map { Line(n: first + i * size + $0) }
            try socket.push(.events(channel: channel, seq: seq + UInt64(i), batch: Batch(dropped: dropped, records: records)))
        }
    }

    @Test func aSlowConsumerGetsEveryEventRecordOrItsCountInDropped() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs, as: Batch.self) }
        let channel = subscription.channel
        var updates = subscription.makeAsyncIterator()
        var received: [Line] = [], dropped: UInt64 = 0, seqs: [UInt64] = []

        // One batch with nobody behind: delivered as sent.
        try push(socket, channel: channel, seq: 1, count: 1, size: 10, first: 0, dropped: 2)
        let first = try #require(try await updates.next())
        #expect(first.kind == .events && first.seq == 1 && first.epoch == "e1")
        #expect(first.value == Batch(dropped: 2, records: (0..<10).map(Line.init)))
        received += first.value.records; dropped += first.value.dropped; seqs.append(first.seq)

        // 30 batches of 100 while the consumer is busy: one update, the newest 2,000 records.
        try push(socket, channel: channel, seq: 2, count: 30, size: 100, first: 10, dropped: 1)
        try await barrier(subscription, socket)
        let merged = try #require(try await updates.next())
        #expect(merged.kind == .events && merged.seq == 31)
        #expect(merged.value.records.count == BelfryDataConnection.maxMergedEventRecords)
        #expect(merged.value.records == (1_010..<3_010).map(Line.init))
        #expect(merged.value.dropped == 30 + 1_000)
        received += merged.value.records; dropped += merged.value.dropped; seqs.append(merged.seq)

        // A few small batches merge without dropping.
        try push(socket, channel: channel, seq: 40, count: 3, size: 5, first: 3_010)
        try await barrier(subscription, socket)
        let small = try #require(try await updates.next())
        #expect(small.seq == 42 && small.value == Batch(records: (3_010..<3_025).map(Line.init)))
        received += small.value.records; dropped += small.value.dropped; seqs.append(small.seq)

        let sentRecords = 10 + 3_000 + 15, serverDropped: UInt64 = 2 + 30
        #expect(UInt64(received.count) + dropped == UInt64(sentRecords) + serverDropped)
        #expect(received.map(\.n) == received.map(\.n).sorted())
        #expect(seqs == seqs.sorted() && Set(seqs).count == seqs.count)

        await subscription.close()
        #expect(try await updates.next() == nil)
        connection.close()
    }

    @Test func rawSubscriptionsMergeEventsAtTheJSONLevel() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs) }
        let channel = subscription.channel

        let lone = Data(#"{"records":[{"n":1,"extra":"kept"}]}"#.utf8)
        socket.push(try DataFrame.events(channel: channel, seq: 1, json: lone).encoded())
        try await barrier(subscription, socket)
        var updates = subscription.makeAsyncIterator()
        // A batch nobody waited behind is passed through byte for byte.
        #expect(try #require(try await updates.next()).value == lone)

        try push(socket, channel: channel, seq: 2, count: 4, size: 3, first: 0, dropped: UInt64.max / 2)
        try await barrier(subscription, socket)
        let merged = try #require(try await updates.next())
        #expect(merged.kind == .events && merged.seq == 5)
        let batch = try BelfryJSON.decoder().decode(Batch.self, from: merged.value)
        #expect(batch.records == (0..<12).map(Line.init))
        // Counts saturate rather than overflow.
        #expect(batch.dropped == .max)

        connection.close()
    }

    @Test func batchesInFlightAtPauseAreCountedInTheFirstUpdateAfterResume() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs, as: Batch.self) }
        let channel = subscription.channel
        var updates = subscription.makeAsyncIterator()
        var received: [Line] = [], dropped: UInt64 = 0, seqs: [UInt64] = []
        func take(_ update: BelfryDataUpdate<Batch>) {
            received += update.value.records; dropped += update.value.dropped; seqs.append(update.seq)
        }

        try push(socket, channel: channel, seq: 1, count: 1, size: 10, first: 0)
        take(try #require(try await updates.next()))

        await subscription.pause()
        #expect(try await socket.sent() == .pause(channel: channel))
        // Sent by the server before it read the pause: discarded here, but counted.
        try push(socket, channel: channel, seq: 2, count: 1, size: 5, first: 10, dropped: 1)
        try push(socket, channel: channel, seq: 3, count: 1, size: 3, first: 15)
        try push(socket, channel: channel, seq: 3, count: 1, size: 3, first: 15)
        try await barrier(subscription, socket)

        await subscription.resume()
        #expect(try await socket.sent() == .resume(channel: channel))
        // The server's own count of what it dropped while paused, with no records.
        try socket.push(.events(channel: channel, seq: 4, batch: Batch(dropped: 7, records: [])))
        let afterResume = try #require(try await updates.next())
        #expect(afterResume.kind == .events && afterResume.seq == 4)
        #expect(afterResume.value == Batch(dropped: 7 + 5 + 1 + 3, records: []))
        take(afterResume)

        // The count is carried once.
        try push(socket, channel: channel, seq: 5, count: 1, size: 2, first: 18)
        let next = try #require(try await updates.next())
        #expect(next.value == Batch(records: [Line(n: 18), Line(n: 19)]))
        take(next)

        let sentRecords: UInt64 = 10 + 5 + 3 + 2, serverDropped: UInt64 = 1 + 7
        #expect(UInt64(received.count) + dropped == sentRecords + serverDropped)
        #expect(received.map(\.n) == [Int](0..<10) + [18, 19])
        #expect(seqs == [1, 4, 5])
        connection.close()
    }

    @Test func aCarriedCountJoinsMergedBatchesAndSnapshotsWhilePausedAreNotCounted() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs) }
        let channel = subscription.channel

        await subscription.pause()
        #expect(try await socket.sent() == .pause(channel: channel))
        try push(socket, channel: channel, seq: 1, count: 2, size: 4, first: 0, dropped: 2)
        try socket.push(.snapshot(channel: channel, seq: 3, state: Line(n: 100)))
        socket.push(try DataFrame.events(channel: channel, seq: 4, json: Data(#"{"records":[{"n":8}],"x":1}"#.utf8)).encoded())
        try await barrier(subscription, socket)
        await subscription.resume()
        #expect(try await socket.sent() == .resume(channel: channel))

        // Two batches the consumer hadn't taken yet merge, and the carried count goes with them.
        try push(socket, channel: channel, seq: 5, count: 2, size: 1, first: 9)
        try await barrier(subscription, socket)
        var updates = subscription.makeAsyncIterator()
        let merged = try #require(try await updates.next())
        #expect(merged.kind == .events && merged.seq == 6)
        let batch = try BelfryJSON.decoder().decode(Batch.self, from: merged.value)
        #expect(batch == Batch(dropped: 2 * (4 + 2) + 1, records: [Line(n: 9), Line(n: 10)]))

        // With nothing carried, a lone batch is passed through as sent again.
        let lone = Data(#"{"records":[{"n":11,"extra":"kept"}]}"#.utf8)
        socket.push(try DataFrame.events(channel: channel, seq: 7, json: lone).encoded())
        #expect(try #require(try await updates.next()).value == lone)
        connection.close()
    }

    @Test func snapshotsStillKeepOnlyTheNewest() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs, as: Line.self) }
        let channel = subscription.channel
        for n in 1...5 { try socket.push(.snapshot(channel: channel, seq: UInt64(n), state: Line(n: n))) }
        try await barrier(subscription, socket)
        var updates = subscription.makeAsyncIterator()
        let update = try #require(try await updates.next())
        #expect(update.kind == .snapshot && update.seq == 5 && update.value == Line(n: 5))
        try socket.push(.snapshot(channel: channel, seq: 6, state: Line(n: 6)))
        #expect(try await updates.next()?.seq == 6)
        connection.close()
    }

    @Test func pendingSnapshotsAndEventsComeOutInSeqOrder() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs) }
        let channel = subscription.channel
        try push(socket, channel: channel, seq: 1, count: 1, size: 1, first: 0)
        try socket.push(.snapshot(channel: channel, seq: 2, state: Line(n: 100)))
        try socket.push(.snapshot(channel: channel, seq: 3, state: Line(n: 101)))
        try push(socket, channel: channel, seq: 4, count: 1, size: 1, first: 1)
        try await barrier(subscription, socket)

        var updates = subscription.makeAsyncIterator()
        let snapshot = try #require(try await updates.next())
        #expect(snapshot.kind == .snapshot && snapshot.seq == 3)
        #expect(try BelfryJSON.decoder().decode(Line.self, from: snapshot.value) == Line(n: 101))
        let events = try #require(try await updates.next())
        #expect(events.kind == .events && events.seq == 4)
        #expect(try BelfryJSON.decoder().decode(Batch.self, from: events.value).records == [Line(n: 0), Line(n: 1)])
        connection.close()
    }

    @Test func pendingUpdatesArriveBeforeTheEnd() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs, as: Batch.self) }
        let channel = subscription.channel
        try push(socket, channel: channel, seq: 1, count: 2, size: 2, first: 0)
        try await barrier(subscription, socket)
        try socket.push(.ended(channel: channel, DataEnded(reason: .targetEnded)))
        var updates = subscription.makeAsyncIterator()
        #expect(try await updates.next()?.value.records == (0..<4).map(Line.init))
        await #expect(throws: BelfryDataError.ended(DataEnded(reason: .targetEnded))) { _ = try await updates.next() }
        #expect(try await updates.next() == nil)
        connection.close()
    }

    @Test func undecodableAndNonBatchPayloadsCloseTheSubscription() async throws {
        let (socket, connection) = try await connect()
        let typed = try await open(socket) { try await connection.subscribe(logs, as: Batch.self) }
        socket.push(try DataFrame.events(channel: typed.channel, seq: 1, json: Data("[1]".utf8)).encoded())
        var updates = typed.makeAsyncIterator()
        await #expect(throws: BelfryDataError.self) { _ = try await updates.next() }
        #expect(try await socket.sent() == .close(channel: typed.channel))

        // A raw subscription takes any JSON, but events that must merge have to be batches.
        let raw = try await open(socket) { try await connection.subscribe(logs) }
        socket.push(try DataFrame.events(channel: raw.channel, seq: 1, json: Data("[1]".utf8)).encoded())
        socket.push(try DataFrame.events(channel: raw.channel, seq: 2, json: Data("[2]".utf8)).encoded())
        #expect(try await socket.sent() == .close(channel: raw.channel))
        var rawUpdates = raw.makeAsyncIterator()
        await #expect(throws: BelfryDataError.self) { _ = try await rawUpdates.next() }
        connection.close()
    }

    @Test func cancellingTheIteratingTaskClosesTheSubscription() async throws {
        let (socket, connection) = try await connect()
        let subscription = try await open(socket) { try await connection.subscribe(logs, as: Batch.self) }
        let iterating = Task {
            var count = 0
            for try await _ in subscription { count += 1 }
            return count
        }
        try push(socket, channel: subscription.channel, seq: 1, count: 1, size: 1, first: 0)
        iterating.cancel()
        #expect(try await socket.sent() == .close(channel: subscription.channel))
        _ = try await iterating.value

        // Cancelled after an update, while waiting (or about to wait) for the next.
        let second = try await open(socket) { try await connection.subscribe(logs, as: Batch.self) }
        let (got, gotOne) = AsyncStream<Void>.makeStream()
        let waiting = Task {
            for try await _ in second { gotOne.yield() }
        }
        try push(socket, channel: second.channel, seq: 1, count: 1, size: 1, first: 0)
        var signals = got.makeAsyncIterator()
        _ = await signals.next()
        waiting.cancel()
        #expect(try await socket.sent() == .close(channel: second.channel))
        try await waiting.value
        connection.close()
    }
}
#endif
