// ClientRequestStateTests.swift

#if os(macOS)
import BelfryCLIKit
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// What became of a terminal's client requests (issue 0214).
@Suite(.timeLimit(.minutes(1))) struct ClientRequestStateTests {
    let body = #"{"v":1,"verb":"session.rename","args":{"name":"s3cret-request"}}"#

    /// A clock that moves one second each time it is read, so every stage has its own time.
    static func ticking() -> @Sendable () -> Date {
        let clock = Mutex(0.0)
        return { Date(timeIntervalSince1970: 1_000_000 + clock.withLock { $0 += 1; return $0 }) }
    }

    func steps(_ record: ClientRequestRecord?) -> [ClientRequestStage] {
        record?.steps.map(\.stage) ?? []
    }

    @Test func noClientAndAClientWithoutTheKindAreTold() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        #expect(try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: "t1").answer == .noClient)
        var state = await hub.requestState(of: "t1")
        #expect(state.controller == ClientControllerInfo(controlled: false))
        #expect(state.requests.map(\.answer) == [.noClient])
        #expect(state.requests.map(\.stage) == [.notSent])

        FakeKindController(.complete("{}")).register(on: hub, terminal: "t1", accepts: ["open/1"], app: "Batty/1.6.5")
        #expect(try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: "t1").answer == .unsupported)
        state = await hub.requestState(of: "t1")
        #expect(state.controller == ClientControllerInfo(controlled: true, accepts: ["open/1"], app: "Batty/1.6.5"))
        let unsupported = try #require(state.requests.last)
        #expect(unsupported.stage == .notSent && unsupported.answer == .unsupported && unsupported.app == "Batty/1.6.5")
        #expect(!unsupported.received)
        #expect(state.requests.count == 2)
        #expect(await hub.requestState(of: "t2") == ClientRequestState(terminal: "t2", controller: ClientControllerInfo(controlled: false)))
    }

    @Test func stagesAppearInOrderWithTheAnswer() async throws {
        let hub = ClientRequests(now: Self.ticking(), wait: ManualTimer().wait)
        let controller = FakeKindController(.receive)
        controller.register(on: hub, terminal: "t1")
        guard case .sent(let call) = try await hub.begin("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1") else {
            Issue.record("not sent"); return
        }
        let request = try #require(await controller.next())
        #expect(request.id == call.id)
        #expect(await controller.next()?.proceed == true)
        let inFlight = try #require(await hub.requestState(of: "t1").requests.first)
        #expect(inFlight.id == call.id && inFlight.kind == "batty/1")
        #expect(inFlight.stage == .received && inFlight.answer == nil && inFlight.received)
        #expect(steps(inFlight) == [.delivered, .received])

        controller.reply(.done, to: call.id, body: #"{"note":"s3cret-answer"}"#, on: hub)
        #expect(await call.outcome().answer == .done)
        let done = try #require(await hub.requestState(of: "t1").requests.first)
        #expect(done.stage == .answered && done.answer == .done && done.received && done.reason == nil)
        #expect(steps(done) == [.delivered, .received, .answered])
        let times = done.steps.map(\.at)
        #expect(times == times.sorted() && Set(times).count == 3)
        #expect(done.createdAt == times.first && done.updatedAt == times.last)
    }

    @Test func timeoutsCancelsAndDeclinesAreRecorded() async throws {
        let timer = ManualTimer()
        let hub = ClientRequests(wait: timer.wait)
        let silent = FakeKindController()
        let first = silent.register(on: hub, terminal: "t1")
        async let noAnswer = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        _ = await silent.next()
        #expect(await hub.requestState(of: "t1").requests.last?.stage == .delivered)
        await timer.waitForSleeper()
        timer.fire()
        #expect(try await noAnswer.answer == .noAnswer)
        hub.unregister(first)

        let receiving = FakeKindController(.receive)
        let second = receiving.register(on: hub, terminal: "t1")
        async let pending = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        _ = await receiving.next()
        _ = await receiving.next()
        hub.demoted(second)
        #expect(try await pending.answer == .pending)
        hub.unregister(second)

        FakeKindController(.decline).register(on: hub, terminal: "t1")
        #expect(try await hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1").answer == .declined)

        let records = await hub.requestState(of: "t1").requests
        #expect(records.map(\.stage) == [.expired, .cancelled, .answered])
        #expect(records.map(\.answer) == [.noAnswer, .pending, .declined])
        #expect(records.map(\.reason) == ["timedOut", "controlMoved", nil])
        #expect(records.map(\.received) == [false, true, false])
        #expect(records.map(steps) == [[.delivered, .expired], [.delivered, .received, .cancelled], [.delivered, .answered]])
    }

    @Test func openRequestsAreKeptWithoutTheirURL() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        FakeController().register(on: hub, terminal: "t1", answer: .opened)
        #expect(try await hub.open("https://example.com/s3cret-path?token=s3cret", in: "t1").answer == .opened)
        let record = try #require(await hub.requestState(of: "t1").requests.first)
        #expect(record.kind == "open/1" && record.answer == .opened && steps(record) == [.delivered, .answered])
        let json = String(decoding: try BelfryJSON.encoder().encode(await hub.requestState(of: "t1")), as: UTF8.self)
        #expect(!json.contains("s3cret") && !json.contains("example.com"))
    }

    @Test func bodiesNeverAppear() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        FakeKindController(.complete(#"{"note":"s3cret-answer"}"#)).register(on: hub, terminal: "t1")
        #expect(try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: "t1").answer == .done)
        let json = String(decoding: try BelfryJSON.encoder().encode(await hub.requestState(of: "t1")), as: UTF8.self)
        #expect(json.contains("batty/1") || json.contains(#"batty\/1"#))
        for secret in ["s3cret", "session.rename", "verb", "body", "claude"] {
            #expect(!json.contains(secret), "\(secret) in \(json)")
        }
    }

    @Test func theHistoryIsBounded() async throws {
        let hub = ClientRequests(now: Self.ticking(), wait: ManualTimer().wait)
        var answered: [String] = []
        for _ in 0..<(ClientRequestHistory.maxRecords + 4) {
            guard case .answered = try await hub.begin("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1") else {
                Issue.record("sent"); return
            }
            answered.append(try #require(await hub.requestState(of: "t1").requests.last?.id))
        }
        let kept = await hub.requestState(of: "t1").requests
        #expect(kept.count == ClientRequestHistory.maxRecords)
        #expect(kept.map(\.id) == Array(answered.suffix(ClientRequestHistory.maxRecords)))

        for index in 0..<ClientRequestHistory.maxTerminals {
            _ = try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "other\(index)")
        }
        #expect(await hub.requestState(of: "t1").requests.isEmpty)
        #expect(await hub.requestState(of: "other0").requests.count == 1)
        #expect(await hub.requestState(of: "other\(ClientRequestHistory.maxTerminals - 1)").requests.count == 1)
    }

    @Test func theLocalTierShowsEveryTerminalAndRefusesAnUnknownOne() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider, clientRequests: hub)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        FakeKindController(.complete("{}")).register(on: hub, terminal: created.id)
        let state = try await tier.requestState(created.id)
        #expect(state.terminal == created.id)
        #expect(state.controller == ClientControllerInfo(controlled: true, accepts: ["batty/1"], app: "Batty/1.7.0"))
        await #expect(throws: PTYProviderError.notFound("nope")) { _ = try await tier.requestState("nope") }
    }

    @Test func aDeviceSeesItOnlyForATerminalItMaySee() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let created = try await server.client(book).create(CreateTerminalRequest(command: "echo"))
            let local = try await server.provider.create(CreateTerminalRequest(command: "local"),
                                                         for: ClientIdentity(deviceName: "server user"))
            let hub = server.server.clientRequests
            _ = try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: created.id)
            _ = try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: local.id)

            let seen = try await server.client(air).clientRequestState(created.id)
            #expect(seen.requests.map(\.answer) == [.noClient])
            await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal \(local.id)", code: BelfryErrorCode.notFound)) {
                _ = try await server.client(air).clientRequestState(local.id)
            }
            try server.server.setPermissions(.standard.union(.observeLocal), for: air.pin)
            #expect(try await server.client(air).clientRequestState(local.id).requests.count == 1)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct InfoClientRequestsTests {
    @Test(arguments: CLITransport.allCases) func infoShowsTheControllerAndRecentRequests(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport, clientRequests: ClientRequests(wait: ManualTimer().wait))
        let created = try await fixture.create()
        let none = await fixture.run(["info", created.id])
        #expect(none.exitCode == .ok)
        #expect(none.stdout.contains("client requests: no client controls this terminal\nrecent requests: -\n"))
        _ = try await fixture.clientRequests.request("batty/1", body: #"{"s3cret":1}"#, wait: .seconds(5), requester: requester, in: created.id)
        FakeKindController(.complete(#"{"s3cret":2}"#)).register(on: fixture.clientRequests, terminal: created.id,
                                                                  accepts: ["batty/1", "open/1"])
        _ = try await fixture.clientRequests.request("batty/1", body: #"{"s3cret":1}"#, wait: .seconds(5), requester: requester, in: created.id)

        let text = await fixture.run(["info", created.id])
        #expect(text.stdout.contains("client requests: Batty/1.7.0 accepts batty/1, open/1\n"))
        #expect(text.stdout.contains(" batty/1 notSent noClient id "))
        #expect(text.stdout.contains(" batty/1 answered done id "))
        #expect(!text.stdout.contains("s3cret"))

        let json = await fixture.run(["info", created.id, "--json"])
        #expect(json.exitCode == .ok)
        #expect(!json.stdout.contains("s3cret"))
        let terminal = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(json.stdout.utf8))
        #expect(terminal.id == created.id)
        struct Details: Decodable { var clientRequests: ClientRequestState }
        let details = try BelfryJSON.decoder().decode(Details.self, from: Data(json.stdout.utf8))
        #expect(details.clientRequests.controller == ClientControllerInfo(controlled: true, accepts: ["batty/1", "open/1"], app: "Batty/1.7.0"))
        #expect(details.clientRequests.requests.map(\.answer) == [.noClient, .done])
        #expect(details.clientRequests.requests.map(\.stage) == [.notSent, .answered])
    }
}
#endif
