// LimitsTests.swift

#if os(macOS)
@testable import BelfryClient
@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import HTTPCore
import Testing

let generousRate = TerminalLimits.Rate(perMinute: 6000, burst: 1000)

func makeLimits(perCreator: Int = 32, agents: Int = 16, server: Int = 128, rate: TerminalLimits.Rate = generousRate,
                serverRate: TerminalLimits.Rate = generousRate, observers: Int = 8) -> TerminalLimits {
    TerminalLimits(activePerCreator: perCreator, agentPerCreator: agents, activeServer: server, createRate: rate,
                   serverCreateRate: serverRate, maxObservers: observers)
}

/// The refusal `body` threw, or nil when it threw something else or nothing.
func limitRefusal(_ body: () async throws -> Void) async -> BelfryLimitRefusal? {
    do {
        try await body()
        return nil
    } catch let refusal as BelfryLimitRefusal {
        return refusal
    } catch BelfryClientError.limit(let refusal) {
        return refusal
    } catch {
        return nil
    }
}

extension BelfryLimitRefusal {
    var scope: LimitScope? {
        if case .terminalLimit(_, _, let scope, _) = self { scope } else { nil }
    }

    var limitAndActive: (Int, Int)? {
        if case .terminalLimit(let limit, let active, _, _) = self { (limit, active) } else { nil }
    }

    var retryAfter: Int? {
        if case .rateLimited(let seconds, _) = self { seconds } else { nil }
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalLimiterTests {
    let book = ClientIdentity(deviceName: "book", keyHash: String(repeating: "a", count: 64))
    let air = ClientIdentity(deviceName: "air", keyHash: String(repeating: "b", count: 64))

    @discardableResult
    func create(_ limiter: TerminalLimiter, _ provider: any PTYProvider, _ purpose: TerminalPurpose = .interactive,
                for client: ClientIdentity) async throws -> CreatedTerminal {
        let request = CreateTerminalRequest(purpose: purpose)
        return try await limiter.create(purpose, for: client, in: provider) { try await provider.create(request, for: client) }
    }

    @Test func eachDeviceHasItsOwnLimitAndEndedTerminalsDontCount() async throws {
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 2))
        let first = try await create(limiter, provider, for: book)
        try await create(limiter, provider, for: book)
        let refusal = await limitRefusal { try await create(limiter, provider, for: book) }
        #expect(refusal?.scope == .device)
        #expect(refusal?.limitAndActive ?? (0, 0) == (2, 2))
        #expect(refusal?.usage?.active == 2)
        try await create(limiter, provider, for: air)

        try await provider.terminate(first.id, by: book)
        let again = try await create(limiter, provider, for: book)
        #expect(again.usage?.active == 2)
        #expect(again.usage?.server == ServerUsage(active: 3, limit: 128))
    }

    @Test func agentsHaveASubLimitThatNeverBlocksInteractive() async throws {
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 3, agents: 1))
        let agent = try await create(limiter, provider, .agent, for: book)
        #expect(agent.purpose == .agent)
        #expect(agent.usage?.agentActive == 1 && agent.usage?.agentLimit == 1)
        let second = await limitRefusal { try await create(limiter, provider, .agent, for: book) }
        #expect(second?.scope == .agent)
        #expect(second?.limitAndActive ?? (0, 0) == (1, 1))
        try await create(limiter, provider, .interactive, for: book)
        let third = try await create(limiter, provider, .interactive, for: book)
        #expect(third.usage?.active == 3 && third.usage?.agentActive == 1)
        #expect(await limitRefusal { try await create(limiter, provider, .interactive, for: book) }?.scope == .device)
        #expect(await limitRefusal { try await create(limiter, provider, .agent, for: book) }?.scope == .device)
        // Another device's agents are counted on their own.
        #expect(try await create(limiter, provider, .agent, for: air).purpose == .agent)
    }

    @Test func theServerLimitCountsEveryRunningTerminal() async throws {
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(server: 2))
        try await create(limiter, provider, for: book)
        _ = try await provider.create(CreateTerminalRequest(), for: ClientIdentity(deviceName: "server user"))
        let refusal = await limitRefusal { try await create(limiter, provider, for: .local("kolo")) }
        #expect(refusal?.scope == .server)
        #expect(refusal?.usage?.server == ServerUsage(active: 2, limit: 2))
        #expect(refusal?.usage?.active == 0)
    }

    @Test func theRateBucketRefillsOnTheClock() async throws {
        let clock = ManualClock()
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(rate: TerminalLimits.Rate(perMinute: 6, burst: 3)), now: { clock.now })
        let first = try await create(limiter, provider, for: book)
        #expect(first.usage?.createsRemaining == 2 && first.usage?.refillSeconds == 10)
        try await create(limiter, provider, for: book)
        let third = try await create(limiter, provider, for: book)
        #expect(third.usage?.createsRemaining == 0)
        #expect(await limitRefusal { try await create(limiter, provider, for: book) }?.retryAfter == 10)
        clock.advance(9)
        let refusal = await limitRefusal { try await create(limiter, provider, for: book) }
        #expect(refusal?.retryAfter == 1)
        #expect(refusal?.usage?.createsRemaining == 0 && refusal?.usage?.refillSeconds == 1)
        clock.advance(1)
        try await create(limiter, provider, for: book)
        // Another device has its own bucket.
        try await create(limiter, provider, for: air)
        clock.advance(60)
        let usage = await limiter.usage(for: book, in: provider)
        #expect(usage.createsRemaining == 3 && usage.refillSeconds == 0 && usage.active == 4)
    }

    @Test func theServerBucketIsShared() async throws {
        let clock = ManualClock()
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(serverRate: TerminalLimits.Rate(perMinute: 2, burst: 2)), now: { clock.now })
        try await create(limiter, provider, for: book)
        try await create(limiter, provider, for: air)
        let refusal = await limitRefusal { try await create(limiter, provider, for: .local("kolo")) }
        #expect(refusal?.retryAfter == 30)
        #expect(refusal?.usage?.createsRemaining == 0)
    }

    @Test func refusedCreatesSpendNoTokens() async throws {
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 1, rate: TerminalLimits.Rate(perMinute: 1, burst: 2)),
                                      now: { Date(timeIntervalSinceReferenceDate: 0) })
        let first = try await create(limiter, provider, for: book)
        for _ in 0..<5 {
            #expect(await limitRefusal { try await create(limiter, provider, for: book) }?.scope == .device)
        }
        try await provider.terminate(first.id, by: book)
        let second = try await create(limiter, provider, for: book)
        #expect(second.usage?.createsRemaining == 0)
    }

    @Test func concurrentCreatesNeverPassTheLimit() async throws {
        let provider = EchoProvider()
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 3))
        let book = self.book
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let request = CreateTerminalRequest()
                    return (try? await limiter.create(.interactive, for: book, in: provider) {
                        try await provider.create(request, for: book)
                    }) != nil
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(successes == 3)
        #expect(await provider.terminals().count == 3)
    }

    @Test func aProviderThatDropsCreatorAndPurposeIsStillCounted() async throws {
        let provider = ForgetfulProvider(base: EchoProvider())
        let limiter = TerminalLimiter(limits: makeLimits(perCreator: 2, agents: 1))
        let agent = try await create(limiter, provider, .agent, for: book)
        #expect(agent.purpose == .agent)
        #expect(await limitRefusal { try await create(limiter, provider, .agent, for: book) }?.scope == .agent)
        try await create(limiter, provider, for: book)
        #expect(await limitRefusal { try await create(limiter, provider, for: book) }?.scope == .device)
    }
}

/// Lists terminals with no creator and the default purpose, as a provider that doesn't record them would.
struct ForgetfulProvider: PTYProvider {
    let base: EchoProvider

    func terminals() async -> [TerminalInfo] {
        await base.terminals().map { info in
            var info = info
            info.creator = nil
            info.purpose = .interactive
            return info
        }
    }

    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        try await base.create(request, for: client)
    }

    func terminate(_ id: String, by client: ClientIdentity) async throws { try await base.terminate(id, by: client) }
    func forget(_ id: String, by client: ClientIdentity) async throws { try await base.forget(id, by: client) }
    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        try await base.attach(id, role: role, for: client)
    }
    func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws { try await base.annotate(id, annotation) }
    func secrets(for id: String) async -> ProcessSecrets? { await base.secrets(for: id) }
}

@Suite struct LimitWireTests {
    let usage = TerminalUsage(active: 16, activeLimit: 32, agentActive: 16, agentLimit: 16, createsRemaining: 2,
                              refillSeconds: 4, server: ServerUsage(active: 40, limit: 128))

    func object(_ value: some Encodable) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(value)) as? [String: Any])
    }

    @Test func refusalBodiesHaveTheAgreedShape() throws {
        let limit = try object(BelfryLimitRefusal.terminalLimit(limit: 16, active: 16, scope: .agent, usage: usage))
        #expect(Set(limit.keys) == ["error", "code", "limit", "active", "scope", "usage"])
        #expect(limit["code"] as? String == "limit_reached")
        #expect(limit["error"] as? String == "terminal limit reached" && limit["scope"] as? String == "agent")
        let usageObject = try #require(limit["usage"] as? [String: Any])
        #expect(Set(usageObject.keys) == ["active", "activeLimit", "agentActive", "agentLimit", "createsRemaining", "refillSeconds", "server"])
        #expect(usageObject["server"] as? [String: Int] == ["active": 40, "limit": 128])

        let rate = try object(BelfryLimitRefusal.rateLimited(retryAfterSeconds: 7, usage: usage))
        #expect(Set(rate.keys) == ["error", "code", "retryAfterSeconds", "usage"])
        #expect(rate["code"] as? String == "rate_limited")
        #expect(rate["error"] as? String == "create rate limit")
        #expect(try object(BelfryLimitRefusal.atCapacity) as? [String: String] == ["error": "server at capacity", "code": "at_capacity"])

        for refusal in [BelfryLimitRefusal.terminalLimit(limit: 32, active: 32, scope: .device, usage: usage),
                        .rateLimited(retryAfterSeconds: 7, usage: usage), .atCapacity] {
            let data = try BelfryJSON.encoder().encode(refusal)
            #expect(try BelfryJSON.decoder().decode(BelfryLimitRefusal.self, from: data) == refusal)
        }
        #expect(throws: DecodingError.self) {
            try BelfryJSON.decoder().decode(BelfryLimitRefusal.self, from: Data(#"{"error":"too many pairing attempts"}"#.utf8))
        }
    }

    @Test func serverAnswersRefusalsWith429Or503AndRetryAfter() throws {
        let rate = try BelfryServer.failure(BelfryLimitRefusal.rateLimited(retryAfterSeconds: 7, usage: usage))
        #expect(rate.status.code == 429)
        #expect(rate.headers.firstValue(named: "Retry-After").map { rate.headers.string(of: $0) } == "7")
        let limit = try BelfryServer.failure(BelfryLimitRefusal.terminalLimit(limit: 32, active: 32, scope: .device, usage: usage))
        #expect(limit.status.code == 429)
        #expect(limit.headers.firstValue(named: "Retry-After") == nil)
        #expect(try BelfryServer.failure(BelfryLimitRefusal.atCapacity).status.code == 503)
    }

    @Test func clientDecodesRefusalsAndLeavesOther429sAlone() throws {
        func response(_ status: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://mini")!, statusCode: status, httpVersion: nil, headerFields: nil)!
        }
        let refusal = BelfryLimitRefusal.rateLimited(retryAfterSeconds: 7, usage: usage)
        #expect(throws: BelfryClientError.limit(refusal)) {
            try BelfryClient.check(try BelfryJSON.encoder().encode(refusal), response(429))
        }
        let scoped = BelfryLimitRefusal.terminalLimit(limit: 16, active: 16, scope: .agent, usage: usage)
        #expect(throws: BelfryClientError.limit(scoped)) {
            try BelfryClient.check(try BelfryJSON.encoder().encode(scoped), response(429))
        }
        #expect(throws: BelfryClientError.limit(.atCapacity)) {
            try BelfryClient.check(Data(#"{"error":"server at capacity"}"#.utf8), response(503))
        }
        #expect(throws: BelfryClientError.http(status: 503, message: "keys unavailable")) {
            try BelfryClient.check(Data(#"{"error":"keys unavailable"}"#.utf8), response(503))
        }
        #expect(throws: BelfryClientError.http(status: 429, message: "too many pairing attempts")) {
            try BelfryClient.check(Data(#"{"error":"too many pairing attempts"}"#.utf8), response(429))
        }
    }

    @Test func purposeDefaultsAndUnknownValuesAreAgents() throws {
        let decoder = BelfryJSON.decoder()
        #expect(try decoder.decode(CreateTerminalRequest.self, from: Data("{}".utf8)).purpose == nil)
        #expect(try decoder.decode(CreateTerminalRequest.self, from: Data(#"{"purpose":"agent"}"#.utf8)).purpose == .agent)
        #expect(try decoder.decode(CreateTerminalRequest.self, from: Data(#"{"purpose":"robot"}"#.utf8)).purpose == .agent)
        #expect(try decoder.decode(LocalCreateRequest.self, from: Data(#"{"arguments":["sh"],"environment":{},"columns":80,"rows":24,"pixelWidth":0,"pixelHeight":0,"labels":{},"kind":"terminal","controllerPolicy":"any","exportSecrets":[]}"#.utf8)).purpose == nil)

        let info = TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, purpose: .agent)
        var object = try #require(JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(info)) as? [String: Any])
        #expect(object["purpose"] as? String == "agent")
        object["purpose"] = nil
        let legacy = try JSONSerialization.data(withJSONObject: object)
        #expect(try decoder.decode(TerminalInfo.self, from: legacy).purpose == .interactive)

        let device = try decoder.decode(DeviceInfo.self, from: Data(#"{"deviceName":"book","keyHash":"aa","permissions":[]}"#.utf8))
        #expect(device.usage == nil)
        let created = CreatedTerminal(terminal: info, secrets: .generate(), usage: usage)
        #expect(try decoder.decode(CreatedTerminal.self, from: BelfryJSON.encoder().encode(created)) == created)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LimitsEndToEndTests {
    @Test func limitsAndUsageOverMutualTLS() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let limits = makeLimits(perCreator: 2, agents: 1)
        try await LoopbackServer.with(pairedClients: [book], limits: limits) { server in
            let client = server.client(book)
            let agent = try await client.create(CreateTerminalRequest(purpose: .agent))
            #expect(agent.purpose == .agent)
            #expect(agent.usage?.active == 1 && agent.usage?.agentActive == 1 && agent.usage?.activeLimit == 2)
            let usage = try #require(try await client.device().usage)
            #expect(usage.active == 1 && usage.agentActive == 1 && usage.agentLimit == 1 && usage.server.active == 1)

            let refused = await limitRefusal { _ = try await client.create(CreateTerminalRequest(purpose: .agent)) }
            #expect(refused?.scope == .agent)
            #expect(refused?.usage?.agentActive == 1)
            let interactive = try await client.create(CreateTerminalRequest())
            #expect(interactive.purpose == .interactive)
            #expect(await limitRefusal { _ = try await client.create(CreateTerminalRequest()) }?.scope == .device)
            #expect(Set(try await client.terminals().map(\.purpose)) == [.agent, .interactive])

            try await client.terminate(agent.id)
            let replacement = try await client.create(CreateTerminalRequest())
            #expect(replacement.usage?.active == 2)
        }
    }

    @Test func theCreateRateIsEnforcedOverTLS() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let limits = makeLimits(rate: TerminalLimits.Rate(perMinute: 6, burst: 1))
        let limiter = TerminalLimiter(limits: limits, now: { Date(timeIntervalSinceReferenceDate: 0) })
        try await LoopbackServer.with(pairedClients: [book], limits: limits, limiter: limiter) { server in
            let client = server.client(book)
            let first = try await client.create(CreateTerminalRequest())
            #expect(first.usage?.createsRemaining == 0)
            let refused = await limitRefusal { _ = try await client.create(CreateTerminalRequest()) }
            #expect(refused?.retryAfter == 10)
            #expect(refused?.usage?.active == 1)
        }
    }

    @Test func observersPastTheCapAreRefused() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], limits: makeLimits(observers: 1)) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest())
            let first = client.stream(created.id, role: .observer)
            let firstReader = FrameReader(first)
            while case let frame = try await firstReader.next(), frame != .geometry(TerminalGrid(columns: 80, rows: 24)) {}
            let second = FrameReader(client.stream(created.id, role: .observer))
            #expect(try await second.next() == .error("terminal \(created.id) already has 1 observers"))
            let controller = client.stream(created.id, role: .controller)
            let controllerReader = FrameReader(controller)
            #expect(try await controllerReader.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await controllerReader.next() == .replayEnd)
            first.close()
            controller.close()
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct LocalTierLimitTests {
    @Test func limitsArePerClientNameAndPurposeDefaultsToAgent() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider, limiter: TerminalLimiter(limits: makeLimits(perCreator: 1, observers: 1)))
        let kolo = try await tier.create(LocalCreateRequest(arguments: ["/bin/sh"]), for: .local("kolo"))
        #expect(kolo.purpose == .agent && kolo.usage?.agentActive == 1)
        let refusal = await limitRefusal { _ = try await tier.create(CreateTerminalRequest(), for: .local("kolo")) }
        #expect(refusal?.scope == .device)
        let batty = try await tier.create(CreateTerminalRequest(purpose: .interactive), for: .local("batty"))
        #expect(batty.purpose == .interactive)
        #expect(await tier.usage(for: .local("batty")).active == 1)
        #expect(await tier.usage(for: .local("other")) .server.active == 2)

        _ = try await tier.attach(kolo.id, role: .observer, for: .local("batty"), secret: nil)
        await #expect(throws: PTYProviderError.conflict("terminal \(kolo.id) already has 1 observers")) {
            _ = try await tier.attach(kolo.id, role: .observer, for: .local("batty"), secret: nil)
        }
    }

    @Test func overTheSocketRefusalsAndUsageAreJSON() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider(), limits: makeLimits(perCreator: 1))
        let (code, body) = try await rawRequest(server.path, .post, BelfryPaths.terminals, client: "kolo", body: Data("{}".utf8))
        #expect(code == 201)
        let created = try BelfryJSON.decoder().decode(CreatedTerminal.self, from: body)
        #expect(created.purpose == .agent && created.usage?.active == 1)

        let (refusedCode, refusedBody) = try await rawRequest(server.path, .post, BelfryPaths.terminals, client: "kolo",
                                                              body: Data("{}".utf8))
        #expect(refusedCode == 429)
        #expect(try BelfryJSON.decoder().decode(BelfryLimitRefusal.self, from: refusedBody).scope == .device)

        let (usageCode, usageBody) = try await rawRequest(server.path, .get, BelfryLocalPaths.usage, client: "kolo")
        #expect(usageCode == 200)
        let usage = try BelfryJSON.decoder().decode(TerminalUsage.self, from: usageBody)
        #expect(usage.active == 1 && usage.agentActive == 1 && usage.server == ServerUsage(active: 1, limit: 128))
        let other = try BelfryJSON.decoder().decode(TerminalUsage.self,
                                                    from: try await rawRequest(server.path, .get, BelfryLocalPaths.usage, client: "batty").body)
        #expect(other.active == 0 && other.server.active == 1)

        let cli = UnixSocketLocalTierClient(socketPath: server.path, client: "kolo")
        await #expect(throws: LocalTierError.refused("terminal limit reached (device: 1 of 1)")) {
            _ = try await cli.create(LocalCreateRequest(arguments: ["/bin/sh"]))
        }
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct EndedRetentionTests {
    @Test func evictsOldestFirstByCountAndBytes() {
        let ended = [(id: "a", bytes: 10), (id: "b", bytes: 10), (id: "c", bytes: 10)]
        #expect(EndedTerminalRetention(maxRecords: 2, maxTotalBytes: 1000).evictions(ended) == ["a"])
        #expect(EndedTerminalRetention(maxRecords: 100, maxTotalBytes: 15).evictions(ended) == ["a", "b"])
        #expect(EndedTerminalRetention(maxRecords: 3, maxTotalBytes: 30).evictions(ended).isEmpty)
    }

    @Test func cutsTheOldestEndedBeforeEvictingAny() {
        let ended = [(id: "a", bytes: 10), (id: "b", bytes: 10), (id: "c", bytes: 10)]
        func cuts(_ retention: EndedTerminalRetention) -> EndedTerminalRetention.Cuts { retention.cuts(ended) }
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 3, maxTotalBytes: 30)) == .init())
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 3, maxTotalBytes: 24)) == .init(trims: ["a"]))
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 3, maxTotalBytes: 18)) == .init(trims: ["a", "b"]))
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 3, maxTotalBytes: 12)) == .init(trims: ["a", "b", "c"]))
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 3, maxTotalBytes: 8)) == .init(trims: ["b", "c"], evictions: ["a"]))
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 2, maxTotalBytes: 1000)) == .init(evictions: ["a"]))
        #expect(cuts(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 2, maxTotalBytes: 14)) == .init(trims: ["b"], evictions: ["a"]))
        #expect(EndedTerminalRetention().maxTotalBytes == 256 << 20)
    }

    /// Runs three processes that each print 8 bytes and exit at once, one after another, and
    /// returns their ids and the provider.
    func runThree(_ retention: EndedTerminalRetention) async throws -> (ShellProvider, [String]) {
        let (changes, changed) = AsyncStream<[TerminalInfo]>.makeStream()
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin"],
                                                          homeDirectory: NSTemporaryDirectory(), endedRetention: retention,
                                                          onChange: { changed.yield($0) }))
        var ids: [String] = []
        var updates = changes.makeAsyncIterator()
        for _ in 0..<3 {
            let created = try await provider.create(CreateTerminalRequest(command: "printf abcdefgh"), for: .local("test"))
            ids.append(created.id)
            while let terminals = await updates.next(),
                  terminals.first(where: { $0.id == created.id })?.state != .exited(code: 0) {}
        }
        return (provider, ids)
    }

    @Test func evictsTheOldestEndedPastTheRecordCount() async throws {
        let (provider, ids) = try await runThree(EndedTerminalRetention(maxRecords: 2))
        #expect(await provider.terminals().map(\.id) == Array(ids.dropFirst()))
        await #expect(throws: PTYProviderError.notFound(ids[0])) { try await provider.forget(ids[0], by: .local("test")) }
    }

    @Test func trimsEndedScrollbackThenEvictsByBytes() async throws {
        // Trimmed to 4 bytes each, three hold 12 > 8, so only the oldest goes; untrimmed (8 bytes
        // each) only the newest would fit.
        let (provider, ids) = try await runThree(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 100, maxTotalBytes: 8))
        #expect(await provider.terminals().map(\.id) == Array(ids.dropFirst()))
    }

    @Test func overTheBudgetCutsTheOldestEndedAndKeepsEveryRecord() async throws {
        // Three hold 24 > 20: cutting the oldest to 4 bytes brings them to 20, so none is evicted.
        let (provider, ids) = try await runThree(EndedTerminalRetention(scrollbackBytes: 4, maxRecords: 100, maxTotalBytes: 20))
        #expect(await provider.terminals().map(\.id) == ids)
        let oldest = try await provider.outputTail(ids[0], maxBytes: 1024)
        #expect(oldest.bytes == Data("efgh".utf8) && oldest.truncated)
        for id in ids.dropFirst() {
            let tail = try await provider.outputTail(id, maxBytes: 1024)
            #expect(tail.bytes == Data("abcdefgh".utf8) && !tail.truncated)
        }
    }
}

extension WebServerTests {
    @Test func browserCreatesAreLimitedAsOneInteractiveCreator() async throws {
        let server = try await start(limits: makeLimits(perCreator: 1))
        defer { server.stop.finish() }
        let cookie = try await signIn(server)
        let body = Data(#"{"columns":80,"rows":24,"pixelWidth":0,"pixelHeight":0,"purpose":"agent"}"#.utf8)
        let (created, info, _) = try await request(server, "POST", "/api/terminals", login: owner, cookie: cookie,
                                                   origin: server.origin, body: body)
        #expect(created == 201)
        let terminal = try BelfryJSON.decoder().decode(TerminalInfo.self, from: info)
        #expect(terminal.purpose == .interactive && terminal.creator == .local(client: "browser"))
        let (refused, refusal, _) = try await request(server, "POST", "/api/terminals", login: owner, cookie: cookie,
                                                      origin: server.origin, body: body)
        #expect(refused == 429)
        let decoded = try BelfryJSON.decoder().decode(BelfryLimitRefusal.self, from: refusal)
        #expect(decoded.scope == .device && decoded.usage?.active == 1)
        server.stop.yield()
        try await server.task.value
    }
}
#endif
