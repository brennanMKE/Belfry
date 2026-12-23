// BatchCreateTests.swift

#if os(macOS)
@testable import BelfryClient
@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

private let fixedNow: @Sendable () -> Date = { Date(timeIntervalSinceReferenceDate: 0) }

private func makeTier(perCreator: Int = 32, agents: Int = 16, burst: Int = 3) -> (LocalTier, EchoProvider) {
    let provider = EchoProvider()
    let limits = makeLimits(perCreator: perCreator, agents: agents, rate: TerminalLimits.Rate(perMinute: 6, burst: burst))
    return (LocalTier(provider: provider, limiter: TerminalLimiter(limits: limits, now: fixedNow)), provider)
}

private func batch(_ count: Int, _ request: CreateTerminalRequest = CreateTerminalRequest(purpose: .interactive))
    -> BatchCreateTerminalsRequest {
    BatchCreateTerminalsRequest(terminals: Array(repeating: request, count: count))
}

@Suite(.timeLimit(.minutes(1))) struct BatchCreateTests {
    let batty = ClientIdentity.local("batty")

    @Test func aBatchOfFiveSpendsOneRateToken() async throws {
        let (tier, provider) = makeTier(burst: 3)
        let response = try await tier.createBatch(batch(5), for: batty)
        #expect(response.results.map(\.status) == Array(repeating: 201, count: 5))
        #expect(response.results.map(\.index) == Array(0..<5))
        #expect(response.created.allSatisfy { $0.usage == nil && $0.purpose == .interactive })
        #expect(response.usage?.active == 5 && response.usage?.createsRemaining == 2)

        _ = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty)
        let last = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty)
        #expect(last.usage?.createsRemaining == 0)
        let refused = await limitRefusal { _ = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty) }
        #expect(refused?.retryAfter == 10)
        #expect(await provider.terminals().count == 7)
    }

    @Test func pastTheActiveLimitItemsAreRefusedInOrderAndNothingIsRolledBack() async throws {
        let (tier, provider) = makeTier(perCreator: 3)
        _ = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty)
        let labelled = (0..<4).map { CreateTerminalRequest(labels: ["slot": "\($0)"], purpose: .interactive) }
        let response = try await tier.createBatch(BatchCreateTerminalsRequest(terminals: labelled), for: batty)
        #expect(response.results.map(\.index) == [0, 1, 2, 3])
        #expect(response.results.map(\.status) == [201, 201, 429, 429])
        #expect(response.results.prefix(2).map { $0.terminal?.labels["slot"] } == ["0", "1"])
        #expect(response.results.suffix(2).allSatisfy {
            $0.refusal?.scope == .device && $0.error?.code == BelfryErrorCode.limitReached && $0.terminal == nil
        })
        #expect(response.usage?.active == 3)
        #expect(await provider.terminals().filter { $0.state == .running }.count == 3)

        let decoded = try BelfryJSON.decoder().decode(BatchCreateTerminalsResponse.self,
                                                      from: BelfryJSON.encoder().encode(response))
        #expect(decoded.results.map(\.refusal) == response.results.map(\.refusal))
        #expect(decoded.results.map(\.error) == response.results.map(\.error))
        #expect(decoded.results.map { $0.terminal?.id } == response.results.map { $0.terminal?.id })
        #expect(decoded.usage == response.usage)
        let raw = try #require(JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(response)) as? [String: Any])
        let third = try #require((raw["results"] as? [[String: Any]])?[2]["error"] as? [String: Any])
        #expect(third["scope"] as? String == "device" && third["limit"] as? Int == 3 && third["code"] as? String == "limit_reached")
    }

    @Test func anEmptyRateBucketRefusesTheWholeBatch() async throws {
        let (tier, provider) = makeTier(burst: 1)
        _ = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty)
        let refused = await limitRefusal { _ = try await tier.createBatch(batch(3), for: batty) }
        #expect(refused?.retryAfter == 10)
        #expect(await provider.terminals().count == 1)
    }

    @Test func aBatchWhoseEveryItemIsRefusedSpendsNoToken() async throws {
        let (tier, _) = makeTier(perCreator: 1, burst: 2)
        let first = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty)
        let response = try await tier.createBatch(batch(2), for: batty)
        #expect(response.results.map(\.status) == [429, 429])
        #expect(response.usage?.createsRemaining == 1)
        try await tier.terminate(first.id, by: batty)
        #expect(try await tier.create(CreateTerminalRequest(purpose: .interactive), for: batty).usage?.createsRemaining == 0)
    }

    @Test func batchesOfZeroOrSeventeenAndBadItemsAreRefusedWhole() async throws {
        let (tier, provider) = makeTier()
        await #expect(throws: PTYProviderError.invalidRequest("a batch has 1 to 16 terminals")) {
            _ = try await tier.createBatch(BatchCreateTerminalsRequest(terminals: []), for: batty)
        }
        await #expect(throws: PTYProviderError.invalidRequest("a batch has 1 to 16 terminals")) {
            _ = try await tier.createBatch(batch(17), for: batty)
        }
        #expect(try await tier.createBatch(batch(16), for: batty).created.count == 16)

        let (fresh, freshProvider) = makeTier()
        var longest = CreateTerminalRequest(purpose: .interactive)
        longest.input = String(repeating: "x", count: BelfryProject.maxCommandBytes) + "\n"
        #expect(longest.inputProblem == nil)
        var items = Array(repeating: CreateTerminalRequest(purpose: .interactive), count: 3)
        items[2].input = String(repeating: "x", count: CreateTerminalRequest.maxInputBytes + 1)
        await #expect(throws: PTYProviderError.invalidRequest("terminals[2]: input must be 1 to \(CreateTerminalRequest.maxInputBytes) bytes")) {
            _ = try await fresh.createBatch(BatchCreateTerminalsRequest(terminals: items), for: batty)
        }
        items[2] = CreateTerminalRequest(tags: ["Not A Tag"])
        await #expect(throws: PTYProviderError.self) {
            _ = try await fresh.createBatch(BatchCreateTerminalsRequest(terminals: items), for: batty)
        }
        #expect(await freshProvider.terminals().isEmpty)
        #expect(await fresh.usage(for: batty).createsRemaining == 3)
        #expect(await provider.terminals().count == 16)
    }

    @Test func interactiveItemsAvoidTheAgentCapAndLocalItemsDefaultToAgent() async throws {
        let (tier, _) = makeTier(agents: 2)
        let shells = try await tier.createBatch(batch(4), for: batty)
        #expect(shells.created.count == 4 && shells.created.allSatisfy { $0.purpose == .interactive })
        let agents = try await tier.createBatch(batch(3, CreateTerminalRequest()), for: batty)
        #expect(agents.results.map(\.status) == [201, 201, 429])
        #expect(agents.created.allSatisfy { $0.purpose == .agent })
        #expect(agents.results[2].refusal?.scope == .agent)
        #expect(agents.usage?.active == 6 && agents.usage?.agentActive == 2)
    }

    @Test func typedInputReachesTheTerminalAfterItsFirstOutput() async throws {
        let (tier, provider) = makeTier()
        var items = batch(2)
        items.terminals[1].input = "make test\n"
        let response = try await tier.createBatch(items, for: batty)
        let id = try #require(response.results[1].terminal?.id)
        let observer = try await tier.attach(id, role: .observer, for: .local("viewer"), secret: nil)
        #expect(observer.replay.isEmpty)
        var frames = observer.frames.makeAsyncIterator()
        await provider.print(Data("$ ".utf8), to: id)
        let prompt = await frames.next()
        let typed = await frames.next()
        await provider.print(Data("ok\n".utf8), to: id)
        let after = await frames.next()
        #expect(prompt == .output(Data("$ ".utf8)))
        #expect(typed == .output(Data("make test\n".utf8)))
        #expect(after == .output(Data("ok\n".utf8)))

        let single = try await tier.create(CreateTerminalRequest(purpose: .interactive, input: "ls\n"), for: batty)
        await provider.print(Data("% ".utf8), to: single.id)
        let tail = try await provider.outputTail(single.id, maxBytes: 100)
        #expect(tail.bytes == Data("% ls\n".utf8))
    }

    @Test func inputIsNeverLoggedOrEchoedInTheTerminal() async throws {
        let (tier, _) = makeTier()
        let secret = "export TOKEN=hunter2\n"
        let created = try await tier.create(CreateTerminalRequest(purpose: .interactive, input: secret), for: batty)
        let json = String(decoding: try BelfryJSON.encoder().encode(created), as: UTF8.self)
        #expect(!json.contains("hunter2"))
        #expect(!LogText.terminalCreated(created.terminal).contains("hunter2"))
        #expect(!String(describing: created.terminal).contains("hunter2"))

        let tooLong = String(repeating: "hunter2", count: CreateTerminalRequest.maxInputBytes / 7 + 1)
        do {
            _ = try await tier.create(CreateTerminalRequest(input: tooLong), for: batty)
            Issue.record("an oversized input was accepted")
        } catch let error as PTYProviderError {
            #expect(!BelfryServer.message(for: error).contains("hunter2"))
        }
    }

    @Test func aProviderThatCantTypeInputRefusesItAndDoesntAdvertiseIt() async throws {
        let provider = ForgetfulProvider(base: EchoProvider())
        let tier = LocalTier(provider: provider, limiter: TerminalLimiter(limits: makeLimits()))
        await #expect(throws: PTYProviderError.conflict("this server can't type input into a terminal")) {
            _ = try await tier.create(CreateTerminalRequest(input: "ls\n"), for: batty)
        }
        await #expect(throws: PTYProviderError.conflict("terminals[0]: this server can't type input into a terminal")) {
            _ = try await tier.createBatch(BatchCreateTerminalsRequest(terminals: [CreateTerminalRequest(input: "ls\n")]), for: batty)
        }
        #expect(BelfryServer.features(of: provider).contains(ServerCapability.terminalsBatch))
        #expect(!BelfryServer.features(of: provider).contains(ServerCapability.terminalsInput))
        #expect(BelfryServer.features(of: EchoProvider()).contains(ServerCapability.terminalsInput))
    }

    @Test func olderRequestsDecodeWithoutInput() throws {
        let request = try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(#"{"command":"top"}"#.utf8))
        #expect(request.input == nil)
        let typed = CreateTerminalRequest(input: "ls\n")
        #expect(try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: BelfryJSON.encoder().encode(typed)) == typed)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ShellTypedInputTests {
    let client = ClientIdentity(deviceName: "test")

    @Test func aShellRunsTheTypedCommandAfterItStarts() async throws {
        let provider = ShellProviderTests().makeProvider()
        let created = try await provider.create(CreateTerminalRequest(input: "echo typed-$((40+2))\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let text = try await ShellProviderTests().read(attachment) { _, text in text.contains("typed-42") }
        #expect(text.contains("typed-42"))
        try await provider.terminate(created.id, by: client)
    }

    @Test func inputIsTypedAfterTheFallbackWhenNothingIsPrinted() async throws {
        let clock = ManualDataClock()
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false,
                                                        environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                        homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200))
        configuration.typedInputClock = clock
        let provider = ShellProvider(configuration: configuration)
        let created = try await provider.create(CreateTerminalRequest(command: "cat", input: "quiet-start\n"), for: client)
        let attachment = try await provider.attach(created.id, role: .controller, for: client)
        let deadlines = await clock.sleepers()
        #expect(deadlines == [.seconds(2)])
        clock.advance(by: .seconds(2))
        let text = try await ShellProviderTests().read(attachment) { _, text in
            text.components(separatedBy: "quiet-start").count > 2
        }
        #expect(text.contains("quiet-start"))
        try await provider.terminate(created.id, by: client)
    }
}

@Suite(.timeLimit(.minutes(1))) struct BatchCreateEndToEndTests {
    @Test func overMutualTLSABatchIsOneCreateWithPerItemResults() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let limits = makeLimits(perCreator: 3, rate: TerminalLimits.Rate(perMinute: 6, burst: 1))
        let limiter = TerminalLimiter(limits: limits, now: fixedNow)
        try await LoopbackServer.with(pairedClients: [book], limits: limits, limiter: limiter) { server in
            let client = server.client(book)
            let info = try await client.info()
            #expect(info.offers(ServerCapability.terminalsBatch) && info.offers(ServerCapability.terminalsInput))

            let requests = (0..<4).map { CreateTerminalRequest(labels: ["slot": "\($0)"], input: $0 == 0 ? "ls\n" : nil) }
            let response = try await client.createBatch(requests)
            #expect(response.results.map(\.status) == [201, 201, 201, 429])
            #expect(response.created.allSatisfy { $0.purpose == .interactive && !$0.secrets.control.value.isEmpty })
            #expect(response.results[3].refusal?.scope == .device)
            #expect(response.usage?.active == 3 && response.usage?.createsRemaining == 0)

            let refused = await limitRefusal { _ = try await client.createBatch([CreateTerminalRequest()]) }
            #expect(refused?.retryAfter == 10)
            await #expect(throws: BelfryClientError.self) { _ = try await client.createBatch([]) }
            #expect(await server.provider.terminals().count == 3)
        }
    }

    @Test func overTheSocketABatchDefaultsToAgentAndAnswersPerItem() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider, limits: makeLimits(agents: 1))
        let cli = UnixSocketLocalTierClient(socketPath: server.path, client: "belfry")
        let response = try await cli.createBatch(BatchCreateTerminalsRequest(terminals: [
            CreateTerminalRequest(purpose: .interactive, input: "cd src\n"), CreateTerminalRequest(), CreateTerminalRequest(),
        ]))
        #expect(response.results.map(\.status) == [201, 201, 429])
        #expect(response.created.map(\.purpose) == [.interactive, .agent])
        #expect(response.results[2].refusal?.scope == .agent)
        #expect(response.usage?.active == 2)
        await #expect(throws: LocalTierError.invalid("a batch has 1 to 16 terminals")) {
            _ = try await cli.createBatch(BatchCreateTerminalsRequest(terminals: []))
        }
        try await server.stop()
    }
}
#endif
