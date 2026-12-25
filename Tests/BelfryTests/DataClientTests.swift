// DataClientTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// `BelfryClient`'s data connection against a real server over pinned mutual TLS, with the fake
/// service and a clock moved by hand.
@Suite(.timeLimit(.minutes(1))) struct DataClientTests {
    typealias Sample = FakeDataService.Sample
    let clock = ManualDataClock()
    let fake = FakeDataService()
    let hub: DataHub

    init() {
        hub = DataHub(services: [fake], clock: clock, epoch: "epoch-1")
    }

    func state(_ source: String, interval: Double = 1, size: Int? = nil) -> FakeDataService.Params {
        FakeDataService.Params(source: source, interval: interval, size: size)
    }

    func subscribe(_ connection: BelfryDataConnection, _ source: String, interval: Double = 1,
                   size: Int? = nil) async throws -> BelfryDataSubscription<Sample> {
        try await connection.subscribe(service: "fake", version: 1, topic: "state",
                                       params: state(source, interval: interval, size: size), as: Sample.self)
    }

    /// The error `work` throws as a `BelfryDataError`, nil when it succeeds.
    func dataError(_ work: () async throws -> Void) async -> BelfryDataError? {
        do { try await work() } catch { return error as? BelfryDataError }
        return nil
    }

    @Test func connectsOnDemandSharesOneConnectionAndReadsHello() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            async let a = client.dataConnection()
            async let b = client.dataConnection()
            let (first, second) = try await (a, b)
            #expect(first === second)
            #expect(first.hello == DataHello(epoch: "epoch-1", capabilities: ["fake/1"], limits: .standard))
            #expect(first.epoch == "epoch-1")
            #expect(first.capabilities == [DataCapability(name: "fake", major: 1)])
            #expect(first.limits == .standard)
            #expect(first.end == nil)
            #expect(await hub.connectionCount == 1)

            first.close()
            #expect(await first.ended() == .closed)
            #expect(!BelfryDataConnectionEnd.closed.shouldReconnect)
            let third = try await client.dataConnection()
            #expect(third !== first)
            third.close()
        }
    }

    @Test func typedAndRawSubscriptionsYieldSnapshotsInOrder() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let typed = try await subscribe(connection, "a")
            #expect(typed.opened == DataOpened(service: "fake", version: 1))
            var updates = typed.makeAsyncIterator()
            #expect(try await updates.next() == BelfryDataUpdate(kind: .snapshot, seq: 1, epoch: "epoch-1", value: Sample(n: 1)))

            let open = DataOpen(service: "fake", version: 1, topic: "state",
                                params: .object(["source": .string("b"), "interval": .int(2)]))
            let raw = try await connection.subscribe(open)
            #expect(raw.channel != typed.channel)
            var rawUpdates = raw.updates.makeAsyncIterator()
            let first = try #require(try await rawUpdates.next())
            #expect(first.seq == 1 && first.kind == .snapshot && first.epoch == "epoch-1")
            #expect(try BelfryJSON.decoder().decode(Sample.self, from: first.value) == Sample(n: 1))

            // Both producers sleep until their next round; one second on, only `a` is due.
            #expect(await clock.sleepers(where: { $0.count == 2 }) == [.seconds(1), .seconds(2)])
            clock.advance(by: .seconds(1))
            #expect(try await updates.next()?.value == Sample(n: 2))
            _ = await clock.sleepers(where: { $0 == [.seconds(2), .seconds(2)] })
            clock.advance(by: .seconds(1))
            let second = try #require(try await rawUpdates.next())
            #expect(second.seq == 2)
            #expect(try BelfryJSON.decoder().decode(Sample.self, from: second.value) == Sample(n: 2))
            #expect(try await updates.next() == BelfryDataUpdate(kind: .snapshot, seq: 3, epoch: "epoch-1", value: Sample(n: 3)))
            connection.close()
        }
    }

    @Test func pauseStopsUpdatesAndResumeSendsOneFreshSnapshot() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "a")
            var updates = subscription.makeAsyncIterator()
            #expect(try await updates.next()?.seq == 1)

            await subscription.pause()
            await subscription.pause()
            // The server reads frames in order, so once this is answered the pause has landed.
            #expect(try await subscription.request("echo", params: ["x": 1], as: [String: Int].self) == ["x": 1])
            _ = await clock.sleepers(where: { $0.isEmpty })
            clock.advance(by: .seconds(5))
            #expect(fake.samples("a") == 1)

            await subscription.resume()
            let fresh = try #require(try await updates.next())
            #expect(fresh.seq == 2)
            #expect(fresh.value == Sample(n: 2))
            connection.close()
        }
    }

    @Test func requestsAnswerTypedAndFailWithTheServersCode() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "a")
            #expect(try await subscription.request(DataRequest(name: "echo", params: .string("hi"))) == .string("hi"))
            #expect(try await subscription.request("echo", as: JSONValue.self) == .null)
            #expect(try await subscription.request("echo", params: state("z"), as: FakeDataService.Params.self).source == "z")

            #expect(await dataError { _ = try await subscription.request(DataRequest(name: "nope")) }
                    == .requestFailed(DataError(code: .unknownRequest)))
            guard case .undecodable = await dataError({ _ = try await subscription.request("echo", params: "text", as: Int.self) }) else {
                Issue.record("a response of the wrong type should be undecodable")
                return
            }
            await subscription.close()
            #expect(await dataError { _ = try await subscription.request(DataRequest(name: "echo")) } == .closed)
            connection.close()
        }
    }

    @Test func refusalsAreTypedErrorsAndLeaveTheConnectionOpen() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            func refusal(_ open: DataOpen) async -> DataErrorCode? {
                guard case .refused(let error) = await dataError({ _ = try await connection.subscribe(open) }) else { return nil }
                return error.code
            }
            let params: JSONValue = .object(["source": .string("a"), "interval": .int(1)])
            #expect(await refusal(DataOpen(service: "nope", version: 1, topic: "state", params: params)) == .unknownService)
            #expect(await refusal(DataOpen(service: "fake", version: 2, topic: "state", params: params)) == .unsupportedVersion)
            #expect(await refusal(DataOpen(service: "fake", version: 1, topic: "other", params: params)) == .unknownRequest)
            #expect(await refusal(DataOpen(service: "fake", version: 1, topic: "state", params: .object([:]))) == .badParams)
            #expect(connection.end == nil)
            let subscription = try await subscribe(connection, "a")
            var updates = subscription.makeAsyncIterator()
            #expect(try await updates.next()?.value == Sample(n: 1))
            connection.close()
        }
    }

    @Test func serverEndedSubscriptionsThrowEnded() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "gone")
            let error = await dataError { for try await _ in subscription {} }
            #expect(error == .ended(DataEnded(reason: .targetEnded)))
            #expect(connection.end == nil)
            connection.close()
        }
    }

    @Test func closeFinishesUpdatesAndFreesTheProducer() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            let subscription = try await subscribe(connection, "a")
            var updates = subscription.makeAsyncIterator()
            #expect(try await updates.next()?.seq == 1)
            await subscription.close()
            await subscription.close()
            #expect(try await updates.next() == nil)
            // Frames are read in order: once `b` has opened, `a`'s close has been handled.
            let other = try await subscribe(connection, "b")
            #expect(other.channel != subscription.channel)
            #expect(await hub.producerCount == 1)
            connection.close()
        }
    }

    @Test func largeSnapshotsUpToTheMessageLimitArrive() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            // Past URLSession's default limit of 1 MiB, within the protocol's 2 MiB.
            let subscription = try await subscribe(connection, "a", size: 1_500_000)
            var updates = subscription.makeAsyncIterator()
            #expect(try await updates.next()?.value.padding?.count == 1_500_000)
            connection.close()
        }
    }

    @Test func aHandOffEndsWithRestartingSoClientsReconnect() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            let connection = try await client.dataConnection()
            let subscription = try await subscribe(connection, "a")
            var updates = subscription.makeAsyncIterator()
            #expect(try await updates.next()?.seq == 1)

            await hub.handOff()
            let end = await connection.ended()
            #expect(end == .restarting(reason: "server restarting"))
            #expect(end.shouldReconnect)
            #expect(await dataError { _ = try await updates.next() } == .disconnected(end))
            #expect(await dataError { _ = try await subscription.request(DataRequest(name: "echo")) } == .disconnected(end))
            // New connections are turned away the same way until the hand-off is over.
            #expect(await dataError { _ = try await client.dataConnection() } == .disconnected(end))

            await hub.cancelHandOff()
            let again = try await client.dataConnection()
            #expect(again !== connection)
            let resubscribed = try await subscribe(again, "a")
            var fresh = resubscribed.makeAsyncIterator()
            #expect(try await fresh.next()?.seq == 1)
            again.close()
        }
    }

    @Test func policyClosesSayDoNotReconnect() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let stranger = try DeviceIdentity.ephemeral(name: "stranger")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            // With no pairing window open, the TLS handshake turns an unpaired key away before
            // any close code can be sent.
            let refused = await dataError({ _ = try await server.client(stranger).dataConnection() })
            guard case .disconnected(.failed(code: nil, _)) = refused else {
                Issue.record("an unpaired device should fail the handshake, not \(String(describing: refused))")
                return
            }

            // 0199: a third connection is served and the oldest is told to reconnect, not 1008.
            let oldest = try await server.client(book).dataConnection()
            let second = try await server.client(book).dataConnection()
            let first = try await server.client(book).dataConnection()
            let replaced = await oldest.ended()
            #expect(replaced == .restarting(reason: BelfryCloseReason.replacedByNewerConnection))
            #expect(replaced.shouldReconnect)
            second.close()

            let subscription = try await subscribe(first, "a")
            #expect(try server.server.unpair(book.pin) == 1)
            let end = await first.ended()
            guard case .policy = end else {
                Issue.record("unpairing should close by policy, not \(end)")
                return
            }
            #expect(end == .policy(reason: BelfryCloseReason.deviceUnpaired))
            #expect(!end.shouldReconnect)
            #expect(await dataError { for try await _ in subscription {} } == .disconnected(end))
        }
    }

    /// 0072: a permissions change that leaves the device paired is 4001, `.permissionsChanged`,
    /// and the reconnect's `hello` lists what the device may use now.
    @Test func aPermissionsChangeSaysReconnectAndTheNewHelloFollowsIt() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let logs = FakeDataService(name: "logs", permissions: [.controlOwn, .logs])
        let hub = DataHub(services: [fake, logs], clock: clock, epoch: "epoch-1")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            let first = try await client.dataConnection()
            #expect(first.capabilities.map(\.name) == ["fake", "logs"])
            let subscription = try await first.subscribe(service: "logs", version: 1, topic: "state",
                                                         params: state("a"), as: Sample.self)

            try server.server.setPermissions([.controlOwn, .observeOthers], for: book.pin)
            let end = await first.ended()
            #expect(end == .permissionsChanged(reason: BelfryCloseReason.permissionsChanged))
            #expect(end.shouldReconnect)
            #expect(await dataError { for try await _ in subscription {} } == .disconnected(end))

            let second = try await client.dataConnection()
            #expect(second !== first)
            #expect(second.capabilities.map(\.name) == ["fake"])
            let refused = await dataError {
                _ = try await second.subscribe(service: "logs", version: 1, topic: "state", params: state("a"), as: Sample.self)
            }
            guard case .refused(let error) = refused else {
                Issue.record("a lost service should be refused, not \(String(describing: refused))")
                return
            }
            #expect(error.code == .notPermitted)
            second.close()
        }
    }

    @Test func pingReturnsWhenTheServerAnswers() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let connection = try await server.client(book).dataConnection()
            try await connection.ping()
            try await connection.ping()
            #expect(connection.end == nil)
            connection.close()
            await #expect(throws: BelfryDataError.disconnected(.closed)) { try await connection.ping() }
        }
    }

    @Test func aBoundServerNeedsTheOwnersToken() async throws {
        let issuer = FakeIssuer(clock: ManualClock())
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], account: issuer.boundBinding(), dataHub: hub) { server in
            let signIn = BelfryAuthChallenge(description: "sign in: this server needs its owner's token")
            await #expect(throws: BelfryClientError.unauthorized(signIn)) { _ = try await server.client(book).dataConnection() }

            let tokens = TokenSource(issuer: issuer)
            let connection = try await server.client(book, token: tokens.provider).dataConnection()
            #expect(connection.capabilities.map(\.name) == ["fake"])
            #expect(tokens.needs == [.signedIn])
            connection.close()
        }
    }
}

/// A data socket a test feeds frames into and reads the client's frames from.
final class FakeDataSocket: BelfryDataSocket, @unchecked Sendable {
    private let inbound: AsyncThrowingStream<Data, any Error>
    private let inboundSink: AsyncThrowingStream<Data, any Error>.Continuation
    private var inboundIterator: AsyncThrowingStream<Data, any Error>.Iterator
    private let sentSink: AsyncStream<Data>.Continuation
    private var sentIterator: AsyncStream<Data>.Iterator
    private let pongs = Mutex<[@Sendable ((any Error)?) -> Void]>([])
    private let pingedSink: AsyncStream<Void>.Continuation
    private var pingedIterator: AsyncStream<Void>.Iterator
    let closedCode = Mutex<Int?>(nil)

    struct Closed: Error {}

    init() {
        (inbound, inboundSink) = AsyncThrowingStream.makeStream()
        inboundIterator = inbound.makeAsyncIterator()
        let (sent, sentSink) = AsyncStream<Data>.makeStream()
        self.sentSink = sentSink
        sentIterator = sent.makeAsyncIterator()
        let (pinged, pingedSink) = AsyncStream<Void>.makeStream()
        self.pingedSink = pingedSink
        pingedIterator = pinged.makeAsyncIterator()
    }

    func push(_ frame: DataFrame) throws { inboundSink.yield(try frame.encoded()) }
    func push(_ data: Data) { inboundSink.yield(data) }

    /// The next frame the client sent.
    func sent() async throws -> DataFrame? {
        guard let data = await sentIterator.next() else { return nil }
        return try DataFrame(decoding: data)
    }

    func send(_ data: Data) async throws { sentSink.yield(data) }

    func receive() async throws -> Data {
        guard let data = try await inboundIterator.next() else { throw Closed() }
        return data
    }

    func close(code: Int, reason: String) {
        closedCode.withLock { $0 = $0 ?? code }
        inboundSink.finish(throwing: Closed())
    }

    func end(after error: any Error) -> BelfryDataConnectionEnd { .failed(code: nil, reason: "fake") }

    func setMaximumMessageSize(_ bytes: Int) {}

    /// Holds the ping until `answerPing`; a ping nobody answers stays open, like a frozen server's.
    func sendPing(_ pong: @escaping @Sendable ((any Error)?) -> Void) {
        pongs.withLock { $0.append(pong) }
        pingedSink.yield()
    }

    /// Returns once the client has sent a ping.
    func pinged() async {
        _ = await pingedIterator.next()
    }

    /// Calls the oldest held ping's handler `times` times with `error`, as URLSession may.
    func answerPing(_ error: (any Error)? = nil, times: Int = 1) {
        let pong = pongs.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        for _ in 0..<times { pong?(error) }
    }
}

/// The connection's own rules, with frames a real server never sends.
@Suite(.timeLimit(.minutes(1))) struct DataConnectionCoreTests {
    let hello = DataHello(epoch: "e1", capabilities: ["fake/1"], limits: .standard)

    func sample(_ channel: UInt32, _ seq: UInt64) throws -> DataFrame {
        try DataFrame.snapshot(channel: channel, seq: seq, state: FakeDataService.Sample(n: Int(seq)))
    }

    @Test func stalePausedAndUnknownPayloadsAreDropped() async throws {
        let socket = FakeDataSocket()
        let core = DataConnectionCore(socket: socket)
        try socket.push(.hello(hello))
        #expect(try await core.start() == hello)

        let (delivered, sink) = AsyncStream<(UInt64, String)>.makeStream()
        let open = DataOpen(service: "fake", version: 1, topic: "state")
        async let opening = core.open(open, sink: DataConnectionCore.Sink(
            deliver: { _, seq, epoch, _ in sink.yield((seq, epoch)); return true }, finish: { _ in sink.finish() }))
        guard case .open(let channel, open) = try await socket.sent() else {
            Issue.record("expected an open")
            return
        }
        // Before `opened`, nothing is delivered.
        try socket.push(sample(channel, 1))
        try socket.push(.opened(channel: channel, DataOpened(service: "fake", version: 1)))
        #expect(try await opening.0 == channel)

        var seqs = delivered.makeAsyncIterator()
        try socket.push(sample(channel, 2))
        try socket.push(sample(channel, 2))
        try socket.push(sample(channel, 1))
        try socket.push(sample(channel + 1, 9))
        socket.push(Data([200, 0, 0, 0, 0]))
        try socket.push(.hello(DataHello(epoch: "e2", capabilities: [], limits: .standard)))
        try socket.push(sample(channel, 3))
        #expect(await seqs.next()! == (2, "e1"))
        #expect(await seqs.next()! == (3, "e1"))

        await core.setPaused(channel, true)
        #expect(try await socket.sent() == .pause(channel: channel))
        async let answer = core.request(DataRequest(name: "echo"), on: channel)
        guard case .request(channel, let id, DataRequest(name: "echo")) = try await socket.sent() else {
            Issue.record("expected a request")
            return
        }
        try socket.push(sample(channel, 4))
        // Frames are read in order: once the response is in, so is snapshot 4.
        try socket.push(.response(channel: channel, requestID: id, .ok(.null)))
        #expect(try await answer == .ok(.null))
        await core.setPaused(channel, false)
        #expect(try await socket.sent() == .resume(channel: channel))
        try socket.push(sample(channel, 5))
        #expect(await seqs.next()!.0 == 5)

        // A malformed frame ends the connection as a protocol error.
        socket.push(Data([16, 0, 0, 0, 1]))
        #expect(await core.ended() == .protocolError(code: 1002, reason: "malformed frame"))
        #expect(socket.closedCode.withLock { $0 } == 1002)
        #expect(await seqs.next().map { $0.0 } == nil)
    }

    @Test func aFirstFrameOtherThanHelloIsAProtocolError() async throws {
        let socket = FakeDataSocket()
        let core = DataConnectionCore(socket: socket)
        try socket.push(.opened(channel: 1, DataOpened(service: "fake", version: 1)))
        await #expect(throws: BelfryDataError.disconnected(.protocolError(code: 1002, reason: "the first frame was not hello"))) {
            _ = try await core.start()
        }
        #expect(socket.closedCode.withLock { $0 } == 1002)
    }

    @Test func closeCodesDecodeIncludingTheOnesURLSessionDoesNotKnow() {
        let restarting = BelfryDataConnectionEnd(closeCode: 1005, closeReason: Data([0x03, 0xF5]) + Data("server restarting".utf8))
        #expect(restarting == .restarting(reason: "server restarting"))
        #expect(restarting.shouldReconnect)
        #expect(BelfryDataConnectionEnd(closeCode: 1005, closeReason: Data([0x03, 0xF0]) + Data("unpaired".utf8))
                == .policy(reason: "unpaired"))
        #expect(BelfryDataConnectionEnd(closeCode: 1008, closeReason: Data("too many".utf8)) == .policy(reason: "too many"))
        #expect(BelfryDataConnectionEnd(closeCode: 1013, closeReason: nil) == .restarting(reason: ""))
        #expect(BelfryDataConnectionEnd(closeCode: 1002, closeReason: nil) == .protocolError(code: 1002, reason: ""))
        #expect(BelfryDataConnectionEnd(closeCode: 1009, closeReason: nil) == .protocolError(code: 1009, reason: ""))
        #expect(BelfryDataConnectionEnd(closeCode: 1011, closeReason: Data("send failed".utf8)) == .failed(code: 1011, reason: "send failed"))
        #expect(BelfryDataConnectionEnd(closeCode: 1005, closeReason: nil) == .failed(code: nil, reason: ""))
        #expect(BelfryDataConnectionEnd(closeCode: 1006, closeReason: nil) == .failed(code: nil, reason: ""))
        let changed = BelfryDataConnectionEnd(closeCode: 1005, closeReason: Data([0x0F, 0xA1]) + Data("device permissions changed".utf8))
        #expect(changed == .permissionsChanged(reason: "device permissions changed"))
        #expect(changed.shouldReconnect)
        #expect(BelfryDataConnectionEnd(closeCode: 4001, closeReason: Data("changed".utf8)) == .permissionsChanged(reason: "changed"))
        #expect(BelfryCloseCode.decode(code: 1005, reason: Data([0x0F, 0xA1])) == (4001, ""))
        #expect(BelfryCloseCode.decode(code: 1008, reason: Data("x".utf8)) == (1008, "x"))

        #expect(!BelfryDataConnectionEnd.policy(reason: "").shouldReconnect)
        #expect(!BelfryDataConnectionEnd.protocolError(code: 1002, reason: "").shouldReconnect)
        #expect(!BelfryDataConnectionEnd.unauthorized(BelfryAuthChallenge()).shouldReconnect)
        #expect(!BelfryDataConnectionEnd.http(status: 404).shouldReconnect)
        #expect(BelfryDataConnectionEnd.http(status: 503).shouldReconnect)
        #expect(BelfryDataConnectionEnd.failed(code: 1011, reason: "").shouldReconnect)
    }
}
#endif
