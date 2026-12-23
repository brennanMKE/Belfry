// ClientKindRequestTests.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
@testable import BelfryServer
import Darwin
import Foundation
import Synchronization
import Testing

/// A controller registered straight on a `ClientRequests` that accepts `batty/1` and answers by
/// its script: `received` to a request, then `done` with `answer` to `proceed`.
final class FakeKindController: Sendable {
    enum Script: Sendable {
        case silent
        case receive
        case complete(String)
        case unsupported
        case decline
    }

    let frames: AsyncStream<ClientRequest>
    private let sink: AsyncStream<ClientRequest>.Continuation
    let role = Mutex(TerminalRole.controller)
    let registration = Mutex<ClientRequests.Registration?>(nil)
    let script: Script

    init(_ script: Script = .silent) {
        self.script = script
        (frames, sink) = AsyncStream.makeStream()
    }

    @discardableResult
    func register(on hub: ClientRequests, terminal: String, accepts: [String] = ["batty/1"], app: String? = "Batty/1.7.0",
                  name: String = "batty") -> ClientRequests.Registration {
        let registration = hub.register(terminal: terminal, advertisement: ClientAdvertisement(accepts: accepts, app: app),
                                        clientName: name, role: { [self] in self.role.withLock { $0 } },
                                        deliver: { [self] frame in
            guard case .clientRequest(let request) = frame else { return }
            self.sink.yield(request)
            // A real stream only queues the frame (the hub delivers under its lock), so answer later.
            Task { self.answer(request, hub: hub) }
        })
        self.registration.withLock { $0 = registration }
        return registration
    }

    private func answer(_ request: ClientRequest, hub: ClientRequests) {
            guard let registration = self.registration.withLock({ $0 }) else { return }
            if request.proceed == true {
                if case .complete(let answer) = self.script {
                    hub.reply(ClientRequestReply(id: request.id, answer: .done, body: answer), from: registration)
                }
                return
            }
            guard request.cancelled == nil else { return }
            switch self.script {
            case .silent: break
            case .receive, .complete: hub.reply(ClientRequestReply(id: request.id, answer: .received), from: registration)
            case .unsupported: hub.reply(ClientRequestReply(id: request.id, answer: .unsupported), from: registration)
            case .decline: hub.reply(ClientRequestReply(id: request.id, answer: .declined), from: registration)
            }
    }

    func next() async -> ClientRequest? {
        var iterator = frames.makeAsyncIterator()
        return await iterator.next()
    }

    /// Every frame not read yet; ends the stream.
    func rest() async -> [ClientRequest] {
        sink.finish()
        var seen: [ClientRequest] = []
        for await frame in frames { seen.append(frame) }
        return seen
    }

    func reply(_ answer: ClientRequestAnswer, to id: String, body: String? = nil, on hub: ClientRequests) {
        guard let registration = registration.withLock({ $0 }) else { return }
        hub.reply(ClientRequestReply(id: id, answer: answer, body: body), from: registration)
    }
}

let requester = ClientRequester(pid: 4242, name: "claude", secret: .status)

@Suite struct ClientKindProtocolTests {
    @Test func kindsAreTokensButNotBelfrysOwn() {
        #expect(ClientKindRequests.kindProblem("batty/1") == nil)
        #expect(ClientKindRequests.kindProblem("open/1") == "open/1 has its own route")
        #expect(ClientKindRequests.kindProblem("Batty/1") != nil)
        #expect(ClientKindRequests.kindProblem("batty") != nil)
    }

    @Test func requestsAreCheckedWithoutQuotingTheBody() {
        #expect(ClientKindRequest(kind: "batty/1", body: "{}").problem == nil)
        #expect(ClientKindRequest(kind: "batty/1", body: "{}").waitSeconds == 60)
        let big = String(repeating: "x", count: ClientKindRequests.maxBodyBytes + 1)
        #expect(ClientKindRequest(kind: "batty/1", body: big).problem == "the body is longer than 16384 bytes")
        #expect(ClientKindRequest(kind: "batty/1", body: String(repeating: "x", count: 16384)).problem == nil)
        #expect(ClientKindRequest(kind: "batty/1", body: "{}", wait: 0).problem == "wait must be 1 to 120 seconds")
        #expect(ClientKindRequest(kind: "batty/1", body: "{}", wait: 121).problem == "wait must be 1 to 120 seconds")
        #expect(ClientKindRequest(kind: "batty/1", body: "{}", wait: 120).problem == nil)
    }

    @Test func framesCarryTheBodyAsAStringAndOpenIsUnchanged() throws {
        let request = ClientRequest(id: "r1", token: "batty/1", body: #"{"verb":"id"}"#, requester: requester, wait: 30)
        let encoded = StreamFrame.clientRequest(request).encoded()
        #expect(try StreamFrame(decoding: encoded) == .clientRequest(request))
        let json = try #require(try JSONSerialization.jsonObject(with: encoded.dropFirst()) as? [String: Any])
        #expect(json["body"] as? String == #"{"verb":"id"}"#)
        #expect(json["requester"] as? [String: AnyHashable] == ["pid": 4242, "name": "claude", "secret": "status"])
        let open = try JSONSerialization.jsonObject(with: StreamFrame.clientRequest(ClientRequest(id: "r1", token: "open/1", url: "https://example.com"))
            .encoded().dropFirst()) as? [String: Any]
        #expect(Set(open?.keys.map { $0 } ?? []) == ["id", "token", "url"])
        let cancel = ClientRequest(id: "r1", token: "batty/1", cancelled: true, reason: .callerGone)
        #expect(try StreamFrame(decoding: StreamFrame.clientRequest(cancel).encoded()) == .clientRequest(cancel))
        let reply = StreamFrame.clientReply(ClientRequestReply(id: "r1", answer: .done, body: #"{"status":"ok"}"#))
        #expect(try StreamFrame(decoding: reply.encoded()) == reply)
        #expect(try StreamFrame(decoding: Data([18]) + Data(#"{"id":"r1","answer":"received"}"#.utf8))
            == .clientReply(ClientRequestReply(id: "r1", answer: .received)))
    }

    @Test func deepNestingIsRefusedBeforeDecoding() throws {
        #expect(!JSONNesting.exceeds(Data(#"{"a":[[1]],"b":"[[[[[[[[[["}"#.utf8), depth: 3))
        #expect(JSONNesting.exceeds(Data(#"{"a":[[[1]]]}"#.utf8), depth: 3))
        #expect(!JSONNesting.exceeds(Data(#"{"a":"\"[[[[[["}"#.utf8), depth: 1))
        let deep = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
        #expect(throws: StreamFrame.DecodeError.malformed(18)) {
            try StreamFrame(decoding: Data([18]) + Data(#"{"id":"r1","answer":"done","x":\#(deep)}"#.utf8))
        }
    }

    @Test func aRefusalSaysWhy() throws {
        for (refusal, reason) in [(ClientRequestRefusal.pending(retryAfterSeconds: 3), "pending"), (.rateLimited(retryAfterSeconds: 9), "rate")] {
            let response = try BelfryServer.failure(refusal)
            #expect(response.status.code == 429)
            guard case .bytes(let buffer) = response.body else { Issue.record("no body"); continue }
            let body = try BelfryJSON.decoder().decode(ErrorBody.self, from: Data(buffer.withReadableSpan { span in (0..<span.count).map { span[$0] } }))
            #expect(body.reason == reason)
            #expect(body.code == BelfryErrorCode.rateLimited)
        }
        let refused = try BelfryServer.failure(ClientRequestCallerRefusal(terminal: "t1"))
        #expect(refused.status.code == 409)
        guard case .bytes(let buffer) = refused.body else { Issue.record("no body"); return }
        let body = try BelfryJSON.decoder().decode(ErrorBody.self, from: Data(buffer.withReadableSpan { span in (0..<span.count).map { span[$0] } }))
        #expect(body.code == "not_in_terminal")
        #expect(body.error.contains("run the command from inside the terminal"))
    }
}

@Suite struct CallerCheckTests {
    static let base: UInt64 = 1_800_000_000_000_000

    /// 100 is the shell (session 100); 200 its child in a session of its own (an agent's command);
    /// 300 a grandchild; 400 an orphan reparented to launchd; 500 runs in the shell's session.
    let table: [Int32: ProcessFacts] = [
        100: ProcessFacts(pid: 100, parent: 50, startTime: base, session: 100, name: "zsh"),
        50: ProcessFacts(pid: 50, parent: 1, startTime: base - 10, session: 50, name: "belfry-host"),
        200: ProcessFacts(pid: 200, parent: 100, startTime: base + 5, session: 200, name: "claude"),
        300: ProcessFacts(pid: 300, parent: 200, startTime: base + 9, session: 300, name: "bash"),
        400: ProcessFacts(pid: 400, parent: 1, startTime: base + 9, session: 400, name: "batty"),
        500: ProcessFacts(pid: 500, parent: 1, startTime: base + 9, session: 100, name: "nohup"),
    ]

    func isPart(_ pid: Int32, startTime: UInt64? = nil, table: [Int32: ProcessFacts]? = nil) -> Bool {
        let table = table ?? self.table
        return ProcessAncestry.isPart(pid, startTime: startTime, ofShell: 100, facts: { table[$0] })
    }

    @Test func theShellItsSessionAndItsDescendantsArePart() {
        #expect(isPart(100))
        #expect(isPart(200))
        #expect(isPart(300))
        #expect(isPart(500))
    }

    @Test func anOrphanAnAncestorAndAStrangerAreNot() {
        #expect(!isPart(400))
        #expect(!isPart(50))
        #expect(!isPart(999))
        #expect(!isPart(1))
        #expect(!ProcessAncestry.isPart(200, ofShell: 1, facts: { table[$0] }))
    }

    @Test func aReusedPidBreaksTheChain() {
        var reused = table
        reused[200]?.startTime = Self.base - 1
        #expect(!isPart(300, table: reused))
        #expect(isPart(300, startTime: Self.base + 9))
        #expect(!isPart(300, startTime: Self.base + 8))
    }

    @Test func theKernelsFactsDescribeThisProcess() throws {
        let mine = try #require(ProcessAncestry.facts(of: getpid()))
        #expect(mine.parent == getppid())
        #expect(mine.session == getsid(0))
        #expect(!mine.name.isEmpty)
        let parent = try #require(ProcessAncestry.facts(of: getppid()))
        #expect(parent.startTime <= mine.startTime)
        #expect(ProcessAncestry.isPart(getpid(), startTime: mine.startTime, ofShell: getppid()))
        #expect(ProcessAncestry.facts(of: -1) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClientKindFlowTests {
    let body = #"{"v":1,"verb":"session.rename","args":{"name":"s3cret-request"}}"#

    @Test func receivedThenProceedThenDone() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let controller = FakeKindController(.complete(#"{"status":"ok","note":"s3cret-answer"}"#))
        controller.register(on: hub, terminal: "t1")
        let response = try await hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        #expect(response == ClientKindResponse(answer: .done, kind: "batty/1", received: true, body: #"{"status":"ok","note":"s3cret-answer"}"#))
        let request = try #require(await controller.next())
        #expect(request.token == "batty/1")
        #expect(request.body == body)
        #expect(request.requester == requester)
        #expect(request.wait == 30)
        #expect(request.proceed == nil)
        let proceed = try #require(await controller.next())
        #expect(proceed == ClientRequest(id: request.id, token: "batty/1", proceed: true))
        #expect(hub.kindCalls("t1") == 0)
    }

    @Test func noAnswerCancelsAndNeverProceeds() async throws {
        let timer = ManualTimer()
        let hub = ClientRequests(wait: timer.wait)
        let controller = FakeKindController()
        controller.register(on: hub, terminal: "t1")
        async let response = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        let request = try #require(await controller.next())
        await timer.waitForSleeper()
        timer.fire()
        #expect(try await response == ClientKindResponse(answer: .noAnswer, kind: "batty/1", received: false))
        #expect(await controller.next() == ClientRequest(id: request.id, token: "batty/1", cancelled: true, reason: .timedOut))
        controller.reply(.received, to: request.id, on: hub)
        controller.reply(.done, to: request.id, body: "{}", on: hub)
        #expect(hub.kindCalls("t1") == 0)
        #expect(await controller.rest().isEmpty)
    }

    @Test func pendingWhenNoDoneComesInTime() async throws {
        let timer = ManualTimer()
        let hub = ClientRequests(wait: timer.wait)
        let controller = FakeKindController(.receive)
        controller.register(on: hub, terminal: "t1")
        async let response = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        let request = try #require(await controller.next())
        #expect(await controller.next()?.proceed == true)
        await timer.waitForSleeper()
        await timer.waitForSleeper()
        timer.fire()
        #expect(try await response == ClientKindResponse(answer: .pending, kind: "batty/1", received: true, reason: .timedOut))
        #expect(await controller.next() == ClientRequest(id: request.id, token: "batty/1", cancelled: true, reason: .timedOut))
    }

    @Test func pendingDetachedAfterReceivedAndNoAnswerBefore() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let received = FakeKindController(.receive)
        let first = received.register(on: hub, terminal: "t1")
        async let detached = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        _ = await received.next()
        _ = await received.next()
        hub.unregister(first)
        #expect(try await detached == ClientKindResponse(answer: .pending, kind: "batty/1", received: true, reason: .detached))

        let silent = FakeKindController()
        let second = silent.register(on: hub, terminal: "t1")
        async let early = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        _ = await silent.next()
        hub.unregister(second)
        #expect(try await early == ClientKindResponse(answer: .noAnswer, kind: "batty/1", received: false))
    }

    @Test func losingControlEndsTheStreamsRequests() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let received = FakeKindController(.receive)
        let first = received.register(on: hub, terminal: "t1")
        async let acknowledged = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1")
        let request = try #require(await received.next())
        #expect(await received.next()?.proceed == true)
        hub.demoted(first)
        #expect(try await acknowledged == ClientKindResponse(answer: .pending, kind: "batty/1", received: true, reason: .detached))
        #expect(await received.next() == ClientRequest(id: request.id, token: "batty/1", cancelled: true, reason: .controlMoved))

        let silent = FakeKindController()
        let second = silent.register(on: hub, terminal: "t2")
        async let early = hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t2")
        let unanswered = try #require(await silent.next())
        hub.demoted(second)
        #expect(try await early == ClientKindResponse(answer: .noAnswer, kind: "batty/1", received: false))
        #expect(await silent.next() == ClientRequest(id: unanswered.id, token: "batty/1", cancelled: true, reason: .controlMoved))
        #expect(hub.kindCalls("t1") == 0 && hub.kindCalls("t2") == 0)
    }

    @Test func aCancelledCallerWithdrawsTheRequest() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let controller = FakeKindController(.receive)
        controller.register(on: hub, terminal: "t1")
        let call = Task { try await hub.request("batty/1", body: body, wait: .seconds(30), requester: requester, in: "t1") }
        let request = try #require(await controller.next())
        #expect(await controller.next()?.proceed == true)
        call.cancel()
        _ = try await call.value
        #expect(await controller.next() == ClientRequest(id: request.id, token: "batty/1", cancelled: true, reason: .callerGone))
        #expect(hub.kindCalls("t1") == 0)
    }

    @Test func oneAwaitingReceivedAndFourReceivedPerTerminal() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let controller = FakeKindController()
        controller.register(on: hub, terminal: "t1")
        var calls: [ClientKindCall] = []
        for index in 0..<4 {
            guard case .sent(let call) = try await hub.begin("batty/1", body: "{}", wait: .seconds(30), requester: requester, in: "t1") else {
                Issue.record("not sent"); return
            }
            #expect(await controller.next()?.id == call.id)
            await #expect(throws: ClientRequestRefusal.pending(retryAfterSeconds: 10)) {
                _ = try await hub.begin("batty/1", body: "{}", wait: .seconds(30), requester: requester, in: "t1")
            }
            controller.reply(.received, to: call.id, on: hub)
            #expect(await controller.next()?.proceed == true, "request \(index)")
            calls.append(call)
        }
        await #expect(throws: ClientRequestRefusal.pending(retryAfterSeconds: 30)) {
            _ = try await hub.begin("batty/1", body: "{}", wait: .seconds(30), requester: requester, in: "t1")
        }
        guard case .answered(let other) = try await hub.begin("batty/1", body: "{}", wait: .seconds(30), requester: requester, in: "t2") else {
            Issue.record("t2 was sent"); return
        }
        #expect(other.answer == .noClient)
        controller.reply(.done, to: calls[0].id, body: "{}", on: hub)
        #expect(await calls[0].outcome().answer == .done)
        guard case .sent = try await hub.begin("batty/1", body: "{}", wait: .seconds(30), requester: requester, in: "t1") else {
            Issue.record("not sent after one ended"); return
        }
    }

    @Test func twentyAMinutePerTerminal() async throws {
        let clock = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let hub = ClientRequests(now: { clock.withLock { $0 } })
        for _ in 0..<20 {
            #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1").answer == .noClient)
        }
        await #expect(throws: ClientRequestRefusal.rateLimited(retryAfterSeconds: 60)) {
            _ = try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1")
        }
        #expect(try await hub.open("https://example.com", in: "t1").answer == .noClient)
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t2").answer == .noClient)
        clock.withLock { $0 += 45 }
        await #expect(throws: ClientRequestRefusal.rateLimited(retryAfterSeconds: 15)) {
            _ = try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1")
        }
        clock.withLock { $0 += 15 }
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1").answer == .noClient)
    }

    @Test func unsupportedNamesTheAppAndNoClientIsSaid() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1")
            == ClientKindResponse(answer: .noClient, kind: "batty/1"))
        let old = FakeKindController(.complete("{}"))
        let registration = old.register(on: hub, terminal: "t1", accepts: ["open/1"], app: "Batty/1.6.5")
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1")
            == ClientKindResponse(answer: .unsupported, kind: "batty/1", app: "Batty/1.6.5"))
        hub.unregister(registration)
        let unnamed = FakeKindController(.complete("{}"))
        let second = unnamed.register(on: hub, terminal: "t1", accepts: [], app: nil, name: "MacBook")
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1").app == "MacBook")
        hub.unregister(second)
        FakeKindController(.unsupported).register(on: hub, terminal: "t1")
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1")
            == ClientKindResponse(answer: .unsupported, kind: "batty/1", app: "Batty/1.7.0"))
        #expect(try await hub.request("other/2", body: "{}", wait: .seconds(5), requester: requester, in: "t1").answer == .unsupported)
    }

    @Test func observersNeverGetRequests() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let observer = FakeKindController(.complete("{}"))
        observer.role.withLock { $0 = .observer }
        let registration = observer.register(on: hub, terminal: "t1")
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1").answer == .noClient)
        #expect(await hub.controller(of: "t1") == ClientControllerInfo(controlled: false))
        let controller = FakeKindController(.complete("{}"))
        controller.register(on: hub, terminal: "t1")
        #expect(await hub.controller(of: "t1") == ClientControllerInfo(controlled: true, accepts: ["batty/1"], app: "Batty/1.7.0"))
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1").answer == .done)
        hub.unregister(registration)
        #expect(await observer.rest().isEmpty)
    }

    @Test func openStillWorksBesideAKindRequest() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let controller = FakeController()
        controller.register(on: hub, terminal: "t1", accepts: ["open/1", "batty/1"], answer: .opened)
        guard case .sent = try await hub.begin("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1") else {
            Issue.record("not sent"); return
        }
        #expect(try await hub.open("https://example.com", in: "t1") == OpenLinkResponse(answer: .opened))
    }

    @Test func aDeclineAndAnOversizedAnswer() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        FakeKindController(.decline).register(on: hub, terminal: "t1")
        #expect(try await hub.request("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t1")
            == ClientKindResponse(answer: .declined, kind: "batty/1"))

        let controller = FakeKindController(.receive)
        controller.register(on: hub, terminal: "t2")
        guard case .sent(let call) = try await hub.begin("batty/1", body: "{}", wait: .seconds(5), requester: requester, in: "t2") else {
            Issue.record("not sent"); return
        }
        _ = await controller.next()
        #expect(await controller.next()?.proceed == true)
        controller.reply(.done, to: call.id, body: String(repeating: "x", count: ClientKindRequests.maxBodyBytes + 1), on: hub)
        #expect(hub.kindCalls("t2") == 1)
        controller.reply(.done, to: call.id, body: "{}", on: hub)
        #expect(await call.outcome() == ClientKindResponse(answer: .done, kind: "batty/1", received: true, body: "{}"))
    }

    @Test func bodiesAreNeverLogged() async throws {
        let lines = Mutex<[String]>([])
        let timer = ManualTimer()
        // Each request sent waits twice on the timer: for `received`, then for `done`.
        let hub = ClientRequests(wait: timer.wait, log: { line in lines.withLock { $0.append(line) } })
        FakeKindController(.complete(#"{"answer":"s3cret-answer"}"#)).register(on: hub, terminal: "t1")
        _ = try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: "t1")
        _ = try await hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: "t2")
        let pending = FakeKindController(.receive)
        pending.register(on: hub, terminal: "t3")
        async let response = hub.request("batty/1", body: body, wait: .seconds(5), requester: requester, in: "t3")
        _ = await pending.next()
        for _ in 0..<4 { await timer.waitForSleeper() }
        timer.fire()
        #expect(try await response.answer == .pending)
        let logged = lines.withLock { $0 }
        #expect(logged.count == 3)
        #expect(logged.allSatisfy { $0.contains("batty/1") && $0.contains("-byte body") })
        #expect(!logged.contains { $0.contains("s3cret") || $0.contains("verb") })
    }
}

@Suite(.timeLimit(.minutes(1))) struct LocalTierRequestTests {
    let now = UInt64(Date().timeIntervalSince1970 * 1_000_000)

    func facts(shellStart: UInt64) -> [Int32: ProcessFacts] {
        [100: ProcessFacts(pid: 100, parent: 1, startTime: shellStart, session: 100, name: "zsh"),
         200: ProcessFacts(pid: 200, parent: 100, startTime: shellStart + 1, session: 200, name: "claude\u{1B}[2J"),
         300: ProcessFacts(pid: 300, parent: 1, startTime: shellStart + 1, session: 300, name: "orphan")]
    }

    func tier(_ table: [Int32: ProcessFacts], hub: ClientRequests) -> (EchoProvider, LocalTier) {
        let provider = EchoProvider()
        return (provider, LocalTier(provider: provider, clientRequests: hub, processFacts: { table[$0] }))
    }

    @Test func aDescendantIsTakenWithWhichSecretItUsed() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let (provider, tier) = tier(facts(shellStart: now - 1_000_000), hub: hub)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"], exportSecrets: [.status, .control]), for: .local("batty"))
        await provider.setPID(created.id, 100)
        let controller = FakeKindController(.complete("{}"))
        controller.register(on: hub, terminal: created.id)
        let request = ClientKindRequest(kind: "batty/1", body: "{}", wait: 10)
        #expect(try await tier.request(created.id, request, secret: created.secrets.status.value, caller: ClientRequestCaller(pid: 200)).answer == .done)
        #expect(await controller.next()?.requester == ClientRequester(pid: 200, name: "claude [2J", secret: .status))
        _ = await controller.next()
        #expect(try await tier.request(created.id, request, secret: created.secrets.control.value, caller: ClientRequestCaller(pid: 100)).answer == .done)
        #expect(await controller.next()?.requester?.secret == .control)
        #expect(try await tier.controller(created.id, secret: created.secrets.status.value).accepts == ["batty/1"])
    }

    @Test func aCallerOutsideTheTerminalIsRefused() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let (provider, tier) = tier(facts(shellStart: now - 1_000_000), hub: hub)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        let secret = created.secrets.status.value
        let request = ClientKindRequest(kind: "batty/1", body: "{}")
        let refusal = ClientRequestCallerRefusal(terminal: created.id)
        await #expect(throws: refusal) { _ = try await tier.request(created.id, request, secret: secret, caller: ClientRequestCaller(pid: 200)) }
        await provider.setPID(created.id, 100)
        await #expect(throws: refusal) { _ = try await tier.request(created.id, request, secret: secret, caller: ClientRequestCaller(pid: 300)) }
        await #expect(throws: refusal) { _ = try await tier.request(created.id, request, secret: secret, caller: ClientRequestCaller(pid: nil)) }
        await #expect(throws: refusal) {
            _ = try await tier.request(created.id, request, secret: secret, caller: ClientRequestCaller(pid: 200, startTime: 7))
        }
        #expect(try await tier.request(created.id, request, secret: secret, caller: ClientRequestCaller(pid: 200)).answer == .noClient)
    }

    @Test func aShellThatStartedAfterTheTerminalIsAReusedPid() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let (provider, tier) = tier(facts(shellStart: now + 60_000_000), hub: hub)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        await provider.setPID(created.id, 100)
        await #expect(throws: ClientRequestCallerRefusal(terminal: created.id)) {
            _ = try await tier.request(created.id, ClientKindRequest(kind: "batty/1", body: "{}"), secret: created.secrets.status.value,
                                       caller: ClientRequestCaller(pid: 200))
        }
    }

    @Test func needsASecretAValidRequestAndARunningTerminal() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let (provider, tier) = tier(facts(shellStart: now - 1_000_000), hub: hub)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        await provider.setPID(created.id, 100)
        let caller = ClientRequestCaller(pid: 200)
        let secret = created.secrets.status.value
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's status secret")) {
            _ = try await tier.request(created.id, ClientKindRequest(kind: "batty/1", body: "{}"), secret: nil, caller: caller)
        }
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's status secret")) {
            _ = try await tier.controller(created.id, secret: "nope")
        }
        await #expect(throws: PTYProviderError.invalidRequest("open/1 has its own route")) {
            _ = try await tier.request(created.id, ClientKindRequest(kind: "open/1", body: "{}"), secret: secret, caller: caller)
        }
        await #expect(throws: PTYProviderError.invalidRequest("wait must be 1 to 120 seconds")) {
            _ = try await tier.request(created.id, ClientKindRequest(kind: "batty/1", body: "{}", wait: 300), secret: secret, caller: caller)
        }
        try await provider.terminate(created.id, by: .local("batty"))
        await #expect(throws: PTYProviderError.conflict("terminal \(created.id) has exited")) {
            _ = try await tier.request(created.id, ClientKindRequest(kind: "batty/1", body: "{}"), secret: secret, caller: caller)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClientKindSocketTests {
    /// Over the local tier's socket, from this process as the terminal's shell: the controller
    /// gets the request, says `received`, gets `proceed`, answers `done`.
    @Test func theWholeExchange() async throws {
        let provider = EchoProvider()
        let hub = ClientRequests()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        await provider.setPID(created.id, getpid())
        let server = try await LocalSocketServer.start(provider: provider, clientRequests: hub)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let controller = try await client.attach(created.id, role: .controller, replay: nil, secret: nil,
                                                 advertisement: ClientAdvertisement(accepts: ["batty/1"], app: "Batty/1.7.0"))
        let requester = UnixSocketLocalTierClient(socketPath: server.path, client: "batty-cli")
        let secret = created.secrets.status.value
        #expect(try await requester.controller(created.id, secret: secret)
            == ClientControllerInfo(controlled: true, accepts: ["batty/1"], app: "Batty/1.7.0"))
        let body = "{\"verb\":\"id\",\"name\":\"caf\u{E9} \\\"q\\\"\"}\n"
        async let answer = requester.clientRequest(created.id, ClientKindRequest(kind: "batty/1", body: body, wait: 30), secret: secret)

        var proceeded = false
        for try await frame in controller.frames {
            guard case .clientRequest(let request) = frame else { continue }
            if request.proceed == true {
                proceeded = true
                try await controller.send(.clientReply(ClientRequestReply(id: request.id, answer: .done, body: #"{"status":"ok"}"#)))
                break
            }
            #expect(request.body == body)
            #expect(request.requester?.pid == getpid())
            #expect(request.requester?.secret == .status)
            try await controller.send(.clientReply(ClientRequestReply(id: request.id, answer: .received)))
        }
        #expect(proceeded)
        #expect(try await answer == ClientKindResponse(answer: .done, kind: "batty/1", received: true, body: #"{"status":"ok"}"#))
        await controller.close()
        try await server.stop()
    }

    /// Closing the caller's connection before the answer tells the controller `callerGone`.
    @Test func aClosedConnectionIsCallerGone() async throws {
        let provider = EchoProvider()
        let hub = ClientRequests()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        await provider.setPID(created.id, getpid())
        let server = try await LocalSocketServer.start(provider: provider, clientRequests: hub)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let controller = try await client.attach(created.id, role: .controller, replay: nil, secret: nil,
                                                 advertisement: ClientAdvertisement(accepts: ["batty/1"]))
        let body = try BelfryJSON.encoder().encode(ClientKindRequest(kind: "batty/1", body: "{}", wait: 30))
        let fd = try Self.post(BelfryLocalPaths.request(created.id), body: body, secret: created.secrets.status.value, socket: server.path)
        var withdrawn: ClientRequest?
        for try await frame in controller.frames {
            guard case .clientRequest(let request) = frame else { continue }
            if request.cancelled == true { withdrawn = request; break }
            try await controller.send(.clientReply(ClientRequestReply(id: request.id, answer: .received)))
            if request.proceed == true { close(fd) }
        }
        #expect(withdrawn?.reason == .callerGone)
        #expect(hub.kindCalls(created.id) == 0)
        await controller.close()
        try await server.stop()
    }

    @Test func aProcessOutsideTheTerminalGetsNotInTerminal() async throws {
        let provider = EchoProvider()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["zsh"]), for: .local("batty"))
        let server = try await LocalSocketServer.start(provider: provider)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        await #expect(throws: LocalTierError.refused(ClientRequestCallerRefusal(terminal: created.id).message)) {
            _ = try await client.clientRequest(created.id, ClientKindRequest(kind: "batty/1", body: "{}"), secret: created.secrets.status.value)
        }
        try await server.stop()
    }

    /// A raw POST on a new connection, left open; the caller closes the descriptor.
    static func post(_ path: String, body: Data, secret: String, socket path_: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(path_.utf8.prefix(raw.count - 1))
            raw.copyBytes(from: bytes)
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { close(fd); throw POSIXError(.ECONNREFUSED) }
        let head = "POST \(path) HTTP/1.1\r\nHost: localhost\r\nBelfry-Client: batty-cli\r\nBelfry-Secret: \(secret)\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        let request = Data(head.utf8) + body
        let written = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == request.count else { close(fd); throw POSIXError(.EIO) }
        return fd
    }
}

@Suite(.timeLimit(.minutes(1))) struct RequestVerbTests {
    func fixture(_ transport: CLITransport, inTerminal: Bool = true) async throws -> (CLIFixture, CreatedTerminal, [String: String]) {
        let fixture = try await CLIFixture.make(transport, clientRequests: ClientRequests(wait: ManualTimer().wait))
        let created = try await fixture.create()
        if inTerminal { await fixture.provider.setPID(created.id, getpid()) }
        return (fixture, created, ["BELFRY_TERMINAL_ID": created.id, "BELFRY_STATUS_SECRET": created.secrets.status.value])
    }

    @Test(arguments: CLITransport.allCases) func printsTheAnswerBody(_ transport: CLITransport) async throws {
        let (fixture, created, env) = try await fixture(transport)
        let controller = FakeKindController(.complete("{\"status\":\"ok\"}\n"))
        controller.register(on: fixture.clientRequests, terminal: created.id)
        let done = await fixture.run(["request", "batty/1", "--wait", "10"], env: env, stdin: "{\"verb\":\"id\"}\n")
        #expect(done.exitCode == .ok)
        #expect(done.stdout == "{\"status\":\"ok\"}\n")
        let request = await controller.next()
        #expect(request?.body == "{\"verb\":\"id\"}\n")
        #expect(request?.wait == 10)
        _ = await controller.next()
        let json = await fixture.run(["request", "batty/1", "--json"], env: env, stdin: "{}")
        #expect(json.exitCode == .ok)
        let decoded = try BelfryJSON.decoder().decode(ClientKindResponse.self, from: Data(json.stdout.utf8))
        #expect(decoded == ClientKindResponse(answer: .done, kind: "batty/1", received: true, body: "{\"status\":\"ok\"}\n"))
    }

    @Test(arguments: CLITransport.allCases) func everyOtherOutcomeExitsOne(_ transport: CLITransport) async throws {
        let (fixture, created, env) = try await fixture(transport)
        let none = await fixture.run(["request", "batty/1"], env: env, stdin: "{}")
        #expect(none.exitCode == .failed)
        #expect(none.stderr == "belfry: no client controls this terminal\n")
        FakeKindController(.complete("{}")).register(on: fixture.clientRequests, terminal: created.id, accepts: ["open/1"], app: "Batty/1.6.5")
        let old = await fixture.run(["request", "batty/1", "--json"], env: env, stdin: "{}")
        #expect(old.exitCode == .failed)
        #expect(old.stderr == "belfry: Batty/1.6.5 can't take batty/1 requests; update it\n")
        #expect(old.stdout.contains(#""app":"Batty\/1.6.5""#))
    }

    @Test(arguments: CLITransport.allCases) func aCallerOutsideTheTerminalIsRefused(_ transport: CLITransport) async throws {
        let (fixture, _, env) = try await fixture(transport, inTerminal: false)
        let refused = await fixture.run(["request", "batty/1"], env: env, stdin: "{}")
        #expect(refused.exitCode == .failed)
        #expect(refused.stderr.contains("isn't part of terminal"))
        #expect(refused.stderr.contains("run the command from inside the terminal"))
    }

    @Test func usageErrorsExitTwo() async throws {
        let (fixture, _, env) = try await fixture(.inProcess)
        #expect(await fixture.run(["request"], env: env, stdin: "{}").exitCode == .usage)
        #expect(await fixture.run(["request", "open/1"], env: env, stdin: "{}").exitCode == .usage)
        #expect(await fixture.run(["request", "Batty"], env: env, stdin: "{}").exitCode == .usage)
        #expect(await fixture.run(["request", "batty/1", "extra"], env: env, stdin: "{}").exitCode == .usage)
        #expect(await fixture.run(["request", "batty/1"], env: env, stdin: "").exitCode == .usage)
        #expect(await fixture.run(["request", "batty/1", "--wait", "0"], env: env, stdin: "{}").exitCode == .usage)
        #expect(await fixture.run(["request", "batty/1", "--wait", "121"], env: env, stdin: "{}").exitCode == .usage)
        let big = String(repeating: "x", count: ClientKindRequests.maxBodyBytes + 1)
        #expect(await fixture.run(["request", "batty/1"], env: env, stdin: big).exitCode == .usage)
        #expect(await fixture.run(["request", "batty/1"], stdin: "{}").exitCode == .usage)
    }

    @Test func helpAndCapabilitiesListIt() async throws {
        let fixture = CLIFixture()
        let capabilities = await fixture.run(["capabilities"], socket: false)
        #expect(capabilities.stdout.contains("\nrequest "))
        let help = await fixture.run(["help", "request"], socket: false)
        #expect(help.stdout.contains("belfry request <kind> [--wait seconds]"))
        #expect(help.stdout.contains("Exit 0 done"))
        #expect(Verbs.named("request")?.flags.map(\.name) == ["wait", "secret-file"])
    }
}
#endif
