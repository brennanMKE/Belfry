// DataErrorReasonTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Each limit refusal carries its `DataErrorReason` to `BelfryClient`, over pinned mutual TLS.
@Suite(.timeLimit(.minutes(1))) struct DataErrorReasonTests {
    /// The `DataError` `work` throws as a refusal or a failed request, nil when it succeeds.
    func dataError(_ work: () async throws -> Void) async -> DataError? {
        do {
            try await work()
        } catch BelfryDataError.refused(let error) {
            return error
        } catch BelfryDataError.requestFailed(let error) {
            return error
        } catch {
            Issue.record("unexpected \(error)")
        }
        return nil
    }

    func state(_ source: String) -> FakeDataService.Params {
        FakeDataService.Params(source: source, interval: 1)
    }

    func subscribe(_ connection: BelfryDataConnection, _ source: String) async throws -> BelfryDataSubscription<FakeDataService.Sample> {
        try await connection.subscribe(service: "fake", version: 1, topic: "state", params: state(source), as: FakeDataService.Sample.self)
    }

    @Test func theOperationBudgetRefusesOpensAndRequestsWithItsReason() async throws {
        var limits = DataLimits.standard
        limits.operationsBurst = 2
        let hub = DataHub(services: [FakeDataService()], limits: limits, clock: ManualDataClock(), epoch: "epoch-1")
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "a")
            #expect(try await subscription.request(DataRequest(name: "echo", params: .int(1))) == .int(1))

            let refused = await dataError { _ = try await subscribe(connection, "b") }
            #expect(refused?.code == .limit && refused?.reason == DataErrorReason.operationBudget)
            #expect(refused?.message?.hasPrefix("too many opens and requests; try again in ") == true)
            let failed = await dataError { _ = try await subscription.request(DataRequest(name: "echo")) }
            #expect(failed?.code == .limit && failed?.reason == DataErrorReason.operationBudget)
            await subscription.close()
            connection.close()
        }
    }

    @Test func aConnectionsSubscriptionCapRefusesWithItsReason() async throws {
        var limits = DataLimits.standard
        limits.subscriptionsPerConnection = 1
        let hub = DataHub(services: [FakeDataService()], limits: limits, clock: ManualDataClock(), epoch: "epoch-1")
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "a")
            #expect(await dataError { _ = try await subscribe(connection, "b") }
                    == DataError(code: .limit, message: "at most 1 subscriptions per connection",
                                 reason: DataErrorReason.perConnectionSubscriptions))
            await subscription.close()
            connection.close()
        }
    }

    @Test func aConnectionsRequestCapFailsWithItsReason() async throws {
        let fake = FakeDataService()
        let hub = DataHub(services: [fake], clock: ManualDataClock(), epoch: "epoch-1")
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "a")
            var starts = fake.slowStarts.makeAsyncIterator()
            var slow: [Task<JSONValue, any Error>] = []
            for n in 1...8 {
                slow.append(Task { try await subscription.request(DataRequest(name: "slow", params: .int(Int64(n)))) })
            }
            for _ in 1...8 { _ = try #require(await starts.next()) }

            #expect(await dataError { _ = try await subscription.request(DataRequest(name: "slow", params: .int(9))) }
                    == DataError(code: .limit, message: "at most 8 requests at once per connection",
                                 reason: DataErrorReason.perConnectionRequests))
            for _ in 1...8 { fake.releaseSlow() }
            var answers: Set<JSONValue> = []
            for task in slow { answers.insert(try await task.value) }
            #expect(answers == Set((1...8).map { JSONValue.int(Int64($0)) }))
            await subscription.close()
            connection.close()
        }
    }

    @Test func logsSubscriptionsPerDeviceAndPerHostRefuseWithTheirReasons() async throws {
        let fixture = LogsFixture()
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        let desk = try DeviceIdentity.ephemeral(name: "desk")
        func query(_ n: Int) -> LogStreamParams { LogStreamParams(query: .predicate(#"process == "p\#(n)""#)) }
        try await LoopbackServer.with(pairedClients: [book, air, desk], dataHub: fixture.hub) { server in
            func open(_ connection: BelfryDataConnection, _ n: Int) async throws -> BelfryDataSubscription<LogBatch> {
                try await connection.subscribe(service: "logs", version: 1, topic: LogsService.Topic.stream, params: query(n), as: LogBatch.self)
            }
            let bookConnection = try await server.client(book).dataConnection()
            let airConnection = try await server.client(air).dataConnection()
            let deskConnection = try await server.client(desk).dataConnection()
            var subscriptions: [BelfryDataSubscription<LogBatch>] = []
            subscriptions.append(try await open(bookConnection, 1))
            subscriptions.append(try await open(bookConnection, 2))
            subscriptions.append(try await open(airConnection, 3))
            subscriptions.append(try await open(airConnection, 4))

            #expect(await dataError { _ = try await open(bookConnection, 1) }
                    == DataError(code: .limit, message: "at most 2 logs/1 subscriptions per device; close one first",
                                 reason: DataErrorReason.perDevice))
            #expect(await dataError { _ = try await open(deskConnection, 5) }
                    == DataError(code: .limit,
                                 message: "the server runs at most 4 distinct logs/1 streams at once; subscribe to one already running or wait for one to close",
                                 reason: DataErrorReason.perHost))
            #expect(fixture.runner.commands.count == 4)
            for subscription in subscriptions { await subscription.close() }
            for connection in [bookConnection, airConnection, deskConnection] { connection.close() }
        }
    }

    @Test func logHistoryBusyAndTooLargeFailWithTheirReasons() async throws {
        let fixture = LogsFixture(maxShowOutputBytes: 2_000) { _ in }
        var starts = fixture.runner.started.makeAsyncIterator()
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: fixture.hub) { server in
            let connection = try await server.client(book).dataConnection()
            let history = try await connection.subscribe(DataOpen(service: "logs", version: 1, topic: LogsService.Topic.history))
            func show() async throws -> LogBatch {
                try await history.request(LogsService.Request.show, params: ShowLines.params(), as: LogBatch.self)
            }
            let first = Task { try await show() }
            let second = Task { try await show() }
            let running = [try #require(await starts.next()), try #require(await starts.next())]
            #expect(await dataError { _ = try await show() }
                    == DataError(code: .limit,
                                 message: "the server runs at most 2 log history requests at once; try again when one finishes",
                                 reason: DataErrorReason.showBusy))
            for process in running { process.end(.exited(0)) }
            #expect(try await first.value == LogBatch(records: []))
            #expect(try await second.value == LogBatch(records: []))

            let large = Task { try await show() }
            let process = try #require(await starts.next())
            process.emit(LogLines.lines(1...20))
            #expect(await dataError { _ = try await large.value }
                    == DataError(code: .limit,
                                 message: "the log since then is more than 2000 bytes; ask with a later since or a narrower query",
                                 reason: DataErrorReason.showTooLarge))
            await history.close()
            connection.close()
        }
        #expect(fixture.runner.commands.count == 3)
    }
}
#endif
