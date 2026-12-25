// CreateOnceTests.swift

#if os(macOS)
@testable import BelfryClient
@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// A clock tests move by hand.
private final class ManualDate: Sendable {
    private let current = Mutex(Date(timeIntervalSinceReferenceDate: 0))
    var now: @Sendable () -> Date { { [self] in current.withLock { $0 } } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 += seconds } }
}

private func makeTier(perCreator: Int = 32, createOnce: CreateOnce = CreateOnce()) -> (LocalTier, EchoProvider) {
    let provider = EchoProvider()
    let tier = LocalTier(provider: provider, limiter: TerminalLimiter(limits: makeLimits(perCreator: perCreator)), createOnce: createOnce)
    return (tier, provider)
}

/// The stream's next value; the suite's time limit is the hang guard.
private func nextSignal(_ stream: AsyncStream<Void>) async throws {
    guard await stream.first(where: { _ in true }) != nil else { throw LoopbackError.streamEnded }
}

@Suite(.timeLimit(.minutes(1))) struct CreateOnceTests {
    let batty = ClientIdentity.local("batty")

    @Test func aRepeatAnswersTheSameTerminalAndStartsNothing() async throws {
        let (tier, provider) = makeTier()
        let request = CreateTerminalRequest(labels: ["slot": "a"], requestID: "0b6d9c1e-repeat")
        let first = try await tier.create(request, for: batty)
        let again = try await tier.create(request, for: batty)
        #expect(again == first)
        #expect(await provider.terminals().count == 1)

        let local = LocalCreateRequest(arguments: ["claude"], requestID: "local-1")
        let spawned = try await tier.create(local, for: batty)
        #expect(try await tier.create(local, for: batty) == spawned)
        #expect(await provider.localRequests.count == 1)
        #expect(await provider.terminals().count == 2)

        let fresh = try await tier.create(CreateTerminalRequest(requestID: "another"), for: batty)
        #expect(fresh.id != first.id)
        _ = try await tier.create(CreateTerminalRequest(), for: batty)
        _ = try await tier.create(CreateTerminalRequest(), for: batty)
        #expect(await provider.terminals().count == 5)
    }

    @Test func anEndedTerminalsCreateStillAnswersWithIt() async throws {
        let (tier, provider) = makeTier()
        let request = CreateTerminalRequest(requestID: "ended")
        let first = try await tier.create(request, for: batty)
        try await tier.terminate(first.id, by: batty)
        #expect(try await tier.create(request, for: batty) == first)
        #expect(await provider.terminals().count == 1)
    }

    @Test func anotherCallersSameIDGetsItsOwnTerminal() async throws {
        let (tier, provider) = makeTier()
        let request = CreateTerminalRequest(requestID: "shared")
        let mine = try await tier.create(request, for: batty)
        let theirs = try await tier.create(request, for: .local("kolo"))
        #expect(mine.id != theirs.id)
        let device = ClientIdentity(deviceName: "book", keyHash: "ab12", localClient: "batty")
        #expect(try await tier.create(request, for: device).id != mine.id)
        #expect(await provider.terminals().count == 3)
    }

    @Test func twoConcurrentCreatesWithOneIDStartOneTerminal() async throws {
        let provider = EchoProvider()
        let (repeats, repeated) = AsyncStream<Void>.makeStream()
        let once = CreateOnce(onRepeat: { repeated.yield() })
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let calls = Mutex(0)
        let create: @Sendable () async throws -> CreatedTerminal = {
            calls.withLock { $0 += 1 }
            started.yield()
            for await _ in gate { break }
            return try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        }
        let firstTask = Task { try await once.run(caller: batty, requestID: "both", create) }
        try await nextSignal(starts)
        let secondTask = Task { try await once.run(caller: batty, requestID: "both", create) }
        try await nextSignal(repeats)
        open.yield()
        let (a, b) = (try await firstTask.value, try await secondTask.value)
        #expect(a == b)
        #expect(calls.withLock { $0 } == 1)
        #expect(await provider.terminals().count == 1)
    }

    @Test func aRepeatWaitingOnAFailedCreateGetsItsFailureAndTheNextOneTriesAgain() async throws {
        let (repeats, repeated) = AsyncStream<Void>.makeStream()
        let once = CreateOnce(onRepeat: { repeated.yield() })
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let failing: @Sendable () async throws -> String = {
            started.yield()
            for await _ in gate { break }
            throw PTYProviderError.spawnFailed("no shell")
        }
        let firstTask = Task { try await once.run(caller: batty, requestID: "fails", failing) }
        try await nextSignal(starts)
        let secondTask = Task { try await once.run(caller: batty, requestID: "fails", failing) }
        try await nextSignal(repeats)
        open.yield()
        await #expect(throws: PTYProviderError.spawnFailed("no shell")) { _ = try await firstTask.value }
        await #expect(throws: PTYProviderError.spawnFailed("no shell")) { _ = try await secondTask.value }
        #expect(await once.count == 0)
        #expect(try await once.run(caller: batty, requestID: "fails") { "made" } == "made")
    }

    @Test func aRefusedCreateIsntRemembered() async throws {
        let (tier, provider) = makeTier(perCreator: 1)
        let blocker = try await tier.create(CreateTerminalRequest(), for: batty)
        let request = CreateTerminalRequest(requestID: "after-refusal")
        #expect(await limitRefusal { _ = try await tier.create(request, for: batty) } != nil)
        try await tier.terminate(blocker.id, by: batty)
        let created = try await tier.create(request, for: batty)
        #expect(created.id != blocker.id && created.state == .running)
        #expect(await provider.terminals().filter { $0.state == .running }.count == 1)
    }

    @Test func answersAreForgottenTenMinutesAfterTheyWereMade() async throws {
        let clock = ManualDate()
        let (tier, provider) = makeTier(createOnce: CreateOnce(now: clock.now))
        let request = CreateTerminalRequest(requestID: "expiring")
        let first = try await tier.create(request, for: batty)
        clock.advance(CreateRequestID.window - 1)
        #expect(try await tier.create(request, for: batty) == first)
        clock.advance(1)
        let second = try await tier.create(request, for: batty)
        #expect(second.id != first.id)
        #expect(await provider.terminals().count == 2)
        #expect(try await tier.create(request, for: batty) == second)
    }

    @Test func pastTheLimitTheOldestAnswerIsForgotten() async throws {
        let clock = ManualDate()
        let once = CreateOnce(limit: 2, now: clock.now)
        let made = Mutex(0)
        let make: @Sendable () async throws -> Int = { made.withLock { $0 += 1; return $0 } }
        #expect(try await once.run(caller: batty, requestID: "a", make) == 1)
        clock.advance(1)
        #expect(try await once.run(caller: batty, requestID: "b", make) == 2)
        clock.advance(1)
        #expect(try await once.run(caller: batty, requestID: "c", make) == 3)
        #expect(await once.count == 2)
        #expect(try await once.run(caller: batty, requestID: "c", make) == 3)
        #expect(try await once.run(caller: batty, requestID: "a", make) == 4)
    }

    @Test func invalidRequestIDsAreRefused() async throws {
        let (tier, provider) = makeTier()
        for bad in ["", "has space", String(repeating: "x", count: CreateRequestID.maxBytes + 1), "tab\there", "caf\u{E9}"] {
            await #expect(throws: PTYProviderError.self) { _ = try await tier.create(CreateTerminalRequest(requestID: bad), for: batty) }
            await #expect(throws: PTYProviderError.self) {
                _ = try await tier.create(LocalCreateRequest(arguments: ["sh"], requestID: bad), for: batty)
            }
            await #expect(throws: PTYProviderError.self) {
                _ = try await tier.createBatch(BatchCreateTerminalsRequest(terminals: [CreateTerminalRequest()], requestID: bad), for: batty)
            }
        }
        #expect(CreateRequestID.isValid(String(repeating: "x", count: CreateRequestID.maxBytes)))
        #expect(CreateRequestID.isValid(UUID().uuidString))
        await #expect(throws: PTYProviderError.invalidRequest("terminals[1]: requestID goes on the batch, not its items")) {
            _ = try await tier.createBatch(BatchCreateTerminalsRequest(terminals: [CreateTerminalRequest(),
                                                                                   CreateTerminalRequest(requestID: "item")]), for: batty)
        }
        #expect(await provider.terminals().isEmpty)
    }

    @Test func aRepeatedBatchAnswersTheFirstBatch() async throws {
        let (tier, provider) = makeTier()
        let batch = BatchCreateTerminalsRequest(terminals: Array(repeating: CreateTerminalRequest(purpose: .interactive), count: 3),
                                                requestID: "project-open")
        let first = try await tier.createBatch(batch, for: batty)
        #expect(try await tier.createBatch(batch, for: batty) == first)
        #expect(await provider.terminals().count == 3)
        #expect(try await tier.create(CreateTerminalRequest(requestID: "project-open"), for: batty).id != first.created[0].id)
    }

    @Test func theCapabilityIsAdvertisedAndTheFieldIsOptionalOnTheWire() throws {
        #expect(BelfryServer.features(of: EchoProvider()).contains(ServerCapability.terminalsCreateOnce))
        let old = try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(#"{"command":"top"}"#.utf8))
        #expect(old.requestID == nil)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(old), as: UTF8.self).contains("requestID"))
        let sent = CreateTerminalRequest(requestID: "r1")
        #expect(try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: BelfryJSON.encoder().encode(sent)) == sent)
        let local = LocalCreateRequest(arguments: ["sh"], requestID: "r2")
        #expect(try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: BelfryJSON.encoder().encode(local)).requestID == "r2")
        let batch = BatchCreateTerminalsRequest(terminals: [CreateTerminalRequest()], requestID: "r3")
        #expect(try BelfryJSON.decoder().decode(BatchCreateTerminalsRequest.self, from: BelfryJSON.encoder().encode(batch)) == batch)
    }
}

/// Issue 0229: what an exec hand-off carries of a `CreateOnce`.
@Suite(.timeLimit(.minutes(1))) struct CreateOnceHandoffTests {
    let batty = ClientIdentity.local("batty")

    func throughAPropertyList(_ remembered: [CreateOnce.Remembered]) throws -> [CreateOnce.Remembered] {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try PropertyListDecoder().decode([CreateOnce.Remembered].self, from: encoder.encode(remembered))
    }

    @Test func rememberedAnswersRoundTripAndAnswerRepeatsInTheNextTable() async throws {
        let clock = ManualDate()
        let (tier, provider) = makeTier(createOnce: CreateOnce(now: clock.now))
        let single = CreateTerminalRequest(requestID: "single")
        let first = try await tier.create(single, for: batty)
        clock.advance(30)
        let batch = BatchCreateTerminalsRequest(terminals: [CreateTerminalRequest(), CreateTerminalRequest()], requestID: "batch")
        let firstBatch = try await tier.createBatch(batch, for: batty)
        _ = try await tier.create(CreateTerminalRequest(requestID: "kolo's"), for: .local("kolo"))
        clock.advance(10)

        let exported = await tier.createOnce.export()
        #expect(exported.map(\.requestID) == ["single", "batch", "kolo's"])
        #expect(exported.map(\.age) == [40, 10, 10])
        #expect(exported[0].terminal == first && exported[0].batch == nil && exported[0].caller == "local:batty")
        #expect(exported[1].batch == firstBatch && exported[1].terminal == nil)
        let decoded = try throughAPropertyList(exported)
        #expect(decoded == exported)

        let (next, nextProvider) = makeTier(createOnce: CreateOnce(now: ManualDate().now))
        #expect(await next.createOnce.restore(decoded, elapsed: 2) == 3)
        #expect(try await next.create(single, for: batty) == first)
        #expect(try await next.createBatch(batch, for: batty) == firstBatch)
        #expect(try await next.create(CreateTerminalRequest(requestID: "kolo's"), for: .local("kolo")) == exported[2].terminal)
        #expect(await nextProvider.terminals().isEmpty)
        // Kinds stay apart: a batch's id doesn't answer a single create.
        #expect(try await next.create(CreateTerminalRequest(requestID: "batch"), for: batty).id != firstBatch.created[0].id)
        #expect(await nextProvider.terminals().count == 1)
        #expect(await provider.terminals().count == 4)
    }

    @Test func anAnswerNearItsEndStillExpiresOnScheduleAfterAHandOff() async throws {
        let before = ManualDate()
        let (tier, _) = makeTier(createOnce: CreateOnce(now: before.now))
        let request = CreateTerminalRequest(requestID: "closing")
        let first = try await tier.create(request, for: batty)
        before.advance(CreateRequestID.window - 10)
        let exported = await tier.createOnce.export()

        // The next image's clock reads something else entirely: only the age and the gap count.
        let after = ManualDate()
        after.advance(-86_400)
        let (next, provider) = makeTier(createOnce: CreateOnce(now: after.now))
        #expect(await next.createOnce.restore(exported, elapsed: 5) == 1)
        after.advance(4)
        #expect(try await next.create(request, for: batty) == first)
        #expect(await provider.terminals().isEmpty)
        after.advance(1)
        let second = try await next.create(request, for: batty)
        #expect(second != first)
        #expect(await provider.terminals().count == 1)
    }

    @Test func expiredMalformedAndAlreadyKnownAnswersAreSkipped() async throws {
        let (tier, _) = makeTier()
        let made = try await tier.create(CreateTerminalRequest(requestID: "made"), for: batty)
        let exported = await tier.createOnce.export()
        let once = CreateOnce(limit: 2)
        let mine = try await once.run(caller: batty, requestID: "made") { made }
        let incoming = exported + [
            CreateOnce.Remembered(caller: "local:batty", requestID: "too-old", age: CreateRequestID.window - 1, terminal: made),
            CreateOnce.Remembered(caller: "local:batty", requestID: "neither", age: 1),
            CreateOnce.Remembered(caller: "local:batty", requestID: "both", age: 1, terminal: made,
                                  batch: BatchCreateTerminalsResponse(results: [], usage: nil)),
        ]
        #expect(await once.restore(incoming, elapsed: 1) == 0)
        #expect(await once.count == 1)
        #expect(try await once.run(caller: batty, requestID: "made") { made } == mine)
        #expect(await once.restore(exported, elapsed: -100) == 0)
    }

    @Test func aCreateStillStartingIsntExported() async throws {
        let once = CreateOnce()
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let provider = EchoProvider()
        let pending = Task {
            try await once.run(caller: batty, requestID: "starting") { () async throws -> CreatedTerminal in
                started.yield()
                for await _ in gate { break }
                return try await provider.create(CreateTerminalRequest(), for: .local("batty"))
            }
        }
        try await nextSignal(starts)
        #expect(await once.count == 1)
        #expect(await once.export().isEmpty)
        open.yield()
        _ = try await pending.value
        #expect(await once.export().map(\.requestID) == ["starting"])
    }

    @Test func pastTheLimitTheOldestRestoredAnswersAreForgotten() async throws {
        let (tier, _) = makeTier()
        let made = try await tier.create(CreateTerminalRequest(), for: batty)
        let incoming = (0..<4).map { CreateOnce.Remembered(caller: "local:batty", requestID: "r\($0)", age: TimeInterval(100 - $0), terminal: made) }
        let once = CreateOnce(limit: 2)
        _ = await once.restore(incoming)
        #expect(await once.export().map(\.requestID) == ["r2", "r3"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct CreateOnceEndToEndTests {
    @Test func overMutualTLSARepeatIsPerDevice() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let pad = try DeviceIdentity.ephemeral(name: "pad")
        try await LoopbackServer.with(pairedClients: [book, pad]) { server in
            let client = server.client(book)
            #expect(try await client.info().offers(ServerCapability.terminalsCreateOnce))
            let request = CreateTerminalRequest(requestID: "lost-answer")
            let first = try await client.create(request)
            let again = try await client.create(request)
            #expect(again.id == first.id && again.secrets == first.secrets)
            let theirs = try await server.client(pad).create(request)
            #expect(theirs.id != first.id)
            #expect(await server.provider.terminals().count == 2)

            let batch = [CreateTerminalRequest(), CreateTerminalRequest()]
            let firstBatch = try await client.createBatch(batch, requestID: "batch-1")
            let againBatch = try await client.createBatch(batch, requestID: "batch-1")
            #expect(againBatch.created.map(\.id) == firstBatch.created.map(\.id))
            #expect(await server.provider.terminals().count == 4)

            do {
                _ = try await client.create(CreateTerminalRequest(requestID: "no spaces allowed"))
                Issue.record("an invalid requestID was accepted")
            } catch BelfryClientError.http(let status, _, _) {
                #expect(status == 400)
            }
            #expect(await server.provider.terminals().count == 4)
        }
    }

    @Test func overTheSocketARepeatAnswersTheSameTerminal() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let cli = UnixSocketLocalTierClient(socketPath: server.path, client: "belfry")
        #expect(try await cli.serverInfo().offers(ServerCapability.terminalsCreateOnce))
        let request = LocalCreateRequest(arguments: ["sh"], requestID: "socket-1")
        let first = try await cli.create(request)
        #expect(try await cli.create(request).id == first.id)
        #expect(await provider.terminals().count == 1)
        await #expect(throws: LocalTierError.invalid(CreateRequestID.problem(with: " ")!)) {
            _ = try await cli.create(LocalCreateRequest(arguments: ["sh"], requestID: " "))
        }
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct CreateOnceCLITests {
    @Test(arguments: CLITransport.allCases) func createSendsARequestIDAndRepeatsWithTheFlag(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let plain = await fixture.run(["create", "--", "sh"], env: ["BELFRY_CLIENT": "kolo"])
        #expect(plain.exitCode == .ok, "\(plain.stderr)")
        let sent = try #require(await fixture.provider.localRequests.last?.requestID)
        #expect(UUID(uuidString: sent) != nil)

        let first = await fixture.run(["create", "--request-id", "agent-7", "--", "sh"], env: ["BELFRY_CLIENT": "kolo"])
        let again = await fixture.run(["create", "--request-id", "agent-7", "--", "sh"], env: ["BELFRY_CLIENT": "kolo"])
        #expect(first.exitCode == .ok && again.exitCode == .ok, "\(first.stderr) \(again.stderr)")
        #expect(first.stdout == again.stdout)
        #expect(await fixture.provider.terminals().count == 2)
        #expect(await fixture.provider.localRequests.count == 2)

        #expect(await fixture.run(["create", "--request-id", "has space", "--", "sh"]).exitCode == .usage)
        #expect(await fixture.run(["create", "--request-id", "", "--", "sh"]).exitCode == .usage)
    }
}
#endif
