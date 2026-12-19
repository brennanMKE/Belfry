// OpenLinkTests.swift

#if os(macOS)
import BelfryCLIKit
@testable import BelfryHost
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
import Foundation
import Synchronization
import Testing

@Suite struct OpenLinkRuleTests {
    @Test(arguments: ["https://example.com", "http://example.com/a/b?q=1#x", "HTTP://EXAMPLE.COM/", "HtTpS://example.com:8443/p",
                      "https://[::1]:3000/cb", "http://localhost:8080/callback?code=abc"])
    func allowsHTTPAndHTTPS(_ url: String) {
        #expect(OpenLink.problem(with: url) == nil)
        #expect(OpenLink.isAllowed(url))
    }

    @Test func refusesOtherSchemesUserinfoAndBadShapes() {
        #expect(OpenLink.problem(with: "javascript:alert(1)") == "only http and https links can be opened")
        #expect(OpenLink.problem(with: "JavaScript://example.com/%0Aalert(1)") == "only http and https links can be opened")
        #expect(OpenLink.problem(with: "file:///etc/passwd") == "only http and https links can be opened")
        #expect(OpenLink.problem(with: "ftp://example.com/x") == "only http and https links can be opened")
        #expect(OpenLink.problem(with: "data:text/html,<script>") == "only http and https links can be opened")
        #expect(OpenLink.problem(with: "x-apple.systempreferences:com.apple") == "only http and https links can be opened")
        #expect(OpenLink.problem(with: "https://bank.example@evil.example/") == "the link names a user or password")
        #expect(OpenLink.problem(with: "https://user:pass@example.com/") == "the link names a user or password")
        #expect(OpenLink.problem(with: "https:///path-only") == "the link has no host")
        #expect(OpenLink.problem(with: "https://exa mple.com") == "the link has spaces or control characters")
        #expect(OpenLink.problem(with: "https://example.com/\u{1B}]0;x") == "the link has spaces or control characters")
        #expect(OpenLink.problem(with: "https://example.com/\u{202E}gnp") == "the link has spaces or control characters")
        #expect(OpenLink.problem(with: "") == "the link is empty")
        #expect(OpenLink.problem(with: "example.com") == "the link isn't a URL")
    }

    @Test func capsTheLengthAt2048Bytes() {
        let base = "https://example.com/"
        let fits = base + String(repeating: "a", count: OpenLink.maxBytes - base.utf8.count)
        #expect(fits.utf8.count == 2048)
        #expect(OpenLink.isAllowed(fits))
        #expect(OpenLink.problem(with: fits + "a") == "the link is longer than 2048 bytes")
    }

    @Test func logsOnlyTheSchemeAndHost() {
        #expect(OpenLink.logSummary("HTTPS://Example.COM/reset?token=s3cret#frag") == "https://example.com")
        #expect(!OpenLink.logSummary("https://example.com/reset?token=s3cret").contains("s3cret"))
    }

    @Test func advertisementParsesTokensAndApp() {
        let parsed = ClientAdvertisement.parse([BelfryPaths.accept: "open/1,show/2,open/1,BAD,x/y,/1", BelfryPaths.app: "Batty/1.7.0\nx"])
        #expect(parsed.accepts == ["open/1", "show/2"])
        #expect(parsed.accepts(ClientRequestToken.open))
        #expect(parsed.app == "Batty/1.7.0 x")
        #expect(ClientAdvertisement.parse([:]) == ClientAdvertisement())
        let long = ClientAdvertisement.parse([BelfryPaths.app: String(repeating: "é", count: 40)])
        #expect(long.app.map { $0.utf8.count <= ClientAdvertisement.maxAppBytes } == true)
        let items = ClientAdvertisement(accepts: ["open/1"], app: "Batty/1.7.0").queryItems
        #expect(items.map(\.name) == ["accept", "app"])
        #expect(items.map(\.value) == ["open/1", "Batty/1.7.0"])
    }

    @Test func framesRoundTripAndAreNeverLiveProviderFrames() throws {
        let request = StreamFrame.clientRequest(ClientRequest(id: "r1", token: "open/1", url: "https://example.com"))
        let reply = StreamFrame.clientReply(ClientRequestReply(id: "r1", answer: .opened))
        #expect(request.encoded().first == 17)
        #expect(reply.encoded().first == 18)
        #expect(try StreamFrame(decoding: request.encoded()) == request)
        #expect(try StreamFrame(decoding: reply.encoded()) == reply)
        #expect(throws: StreamFrame.DecodeError.malformed(17)) { try StreamFrame(decoding: Data([17]) + Data("nope".utf8)) }
        #expect(!StreamGate.isLiveServerFrame(request))
        #expect(!StreamGate.isLiveServerFrame(reply))
        let future = try StreamFrame(decoding: Data([18]) + Data(#"{"id":"r1","answer":"maybeLater","extra":1}"#.utf8))
        #expect(future == .clientReply(ClientRequestReply(id: "r1", answer: .unknown("maybeLater"))))
    }

    @Test func serversListTheToken() {
        #expect(BelfryServer.features(of: EchoProvider()).contains("open/1"))
        #expect(ServerCapability.openLink == "open/1")
    }
}

/// A fake controller stream registered straight on a `ClientRequests`.
final class FakeController: Sendable {
    let requests: AsyncStream<ClientRequest>
    private let sink: AsyncStream<ClientRequest>.Continuation
    let role = Mutex(TerminalRole.controller)
    let registration = Mutex<ClientRequests.Registration?>(nil)

    init() {
        (requests, sink) = AsyncStream.makeStream()
    }

    @discardableResult
    func register(on hub: ClientRequests, terminal: String, accepts: [String] = [ClientRequestToken.open], app: String? = nil,
                  name: String = "batty", answer: ClientRequestAnswer? = nil) -> ClientRequests.Registration {
        let registration = hub.register(terminal: terminal, advertisement: ClientAdvertisement(accepts: accepts, app: app),
                                        clientName: name, role: { [self] in self.role.withLock { $0 } },
                                        deliver: { [self] frame in
            guard case .clientRequest(let request) = frame else { return }
            self.sink.yield(request)
            if let answer, let registration = self.registration.withLock({ $0 }) {
                hub.reply(ClientRequestReply(id: request.id, answer: answer), from: registration)
            }
        })
        self.registration.withLock { $0 = registration }
        return registration
    }

    func next() async -> ClientRequest? {
        var iterator = requests.makeAsyncIterator()
        return await iterator.next()
    }
}

/// A timer the test fires: every `wait` returns on the next `fire()`.
final class ManualTimer: Sendable {
    private let waiters = Mutex<[CheckedContinuation<Void, Never>]>([])
    private let started: AsyncStream<Void>
    private let startedSink: AsyncStream<Void>.Continuation

    init() {
        (started, startedSink) = AsyncStream.makeStream()
    }

    var wait: @Sendable (Duration) async -> Void {
        { [self] _ in
            await withCheckedContinuation { continuation in
                waiters.withLock { $0.append(continuation) }
                startedSink.yield()
            }
        }
    }

    func fire() {
        for waiter in waiters.withLock({ list in defer { list.removeAll() }; return list }) { waiter.resume() }
    }

    func waitForSleeper() async {
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClientRequestsTests {
    let url = "https://example.com/login?next=/"

    @Test func noControllerIsNoClient() async throws {
        let hub = ClientRequests()
        #expect(try await hub.open(url, in: "t1") == OpenLinkResponse(answer: .noClient))
    }

    @Test func aControllerWithoutTheTokenIsUnsupportedWithItsName() async throws {
        let hub = ClientRequests()
        FakeController().register(on: hub, terminal: "t1", accepts: ["show/1"], app: "Batty/1.6.0")
        #expect(try await hub.open(url, in: "t1") == OpenLinkResponse(answer: .unsupported, client: "Batty/1.6.0"))
        let other = ClientRequests()
        FakeController().register(on: other, terminal: "t1", accepts: [], name: "MacBook")
        #expect(try await other.open(url, in: "t1") == OpenLinkResponse(answer: .unsupported, client: "MacBook"))
    }

    @Test func onlyTheControllerGetsTheRequest() async throws {
        let hub = ClientRequests()
        let observer = FakeController()
        observer.role.withLock { $0 = .observer }
        observer.register(on: hub, terminal: "t1", answer: .opened)
        #expect(try await hub.open(url, in: "t1") == OpenLinkResponse(answer: .noClient))
        let controller = FakeController()
        controller.register(on: hub, terminal: "t1", answer: .opened)
        FakeController().register(on: hub, terminal: "t2", answer: .declined)
        #expect(try await hub.open(url, in: "t1") == OpenLinkResponse(answer: .opened))
        let seen = await controller.next()
        #expect(seen?.token == "open/1")
        #expect(seen?.url == url)
    }

    @Test func aDemotedControllerIsPassedOver() async throws {
        let hub = ClientRequests()
        let first = FakeController()
        first.register(on: hub, terminal: "t1", answer: .opened)
        let second = FakeController()
        second.register(on: hub, terminal: "t1", accepts: [], name: "iPad")
        first.role.withLock { $0 = .observer }
        #expect(try await hub.open(url, in: "t1") == OpenLinkResponse(answer: .unsupported, client: "iPad"))
    }

    @Test(arguments: [ClientRequestAnswer.opened, .declined, .unsupported, .unknown("later"), .noClient])
    func passesTheClientsAnswer(_ answer: ClientRequestAnswer) async throws {
        let hub = ClientRequests()
        FakeController().register(on: hub, terminal: "t1", app: "Batty/1.7.0", answer: answer)
        let expected: ClientRequestAnswer = switch answer {
        case .opened, .unsupported: answer
        default: .declined
        }
        let response = try await hub.open(url, in: "t1")
        #expect(response.answer == expected)
        #expect(response.client == (expected == .unsupported ? "Batty/1.7.0" : nil))
    }

    @Test func noAnswerWhenTheTimerFires() async throws {
        let timer = ManualTimer()
        let hub = ClientRequests(wait: timer.wait)
        let controller = FakeController()
        controller.register(on: hub, terminal: "t1")
        async let response = hub.open(url, in: "t1")
        #expect(await controller.next()?.url == url)
        await timer.waitForSleeper()
        timer.fire()
        #expect(try await response == OpenLinkResponse(answer: .noAnswer))
        #expect(!hub.isPending("t1"))
    }

    @Test func noAnswerWhenTheControllerDetaches() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let controller = FakeController()
        let registration = controller.register(on: hub, terminal: "t1")
        async let response = hub.open(url, in: "t1")
        _ = await controller.next()
        hub.unregister(registration)
        #expect(try await response == OpenLinkResponse(answer: .noAnswer))
    }

    @Test func onePendingRequestPerTerminalAndOnlyItsStreamMayAnswer() async throws {
        let hub = ClientRequests(wait: ManualTimer().wait)
        let controller = FakeController()
        let registration = controller.register(on: hub, terminal: "t1")
        let stranger = FakeController()
        let strangerRegistration = stranger.register(on: hub, terminal: "t2")
        async let first = hub.open(url, in: "t1")
        guard let request = await controller.next() else { Issue.record("no request"); return }
        await #expect(throws: ClientRequestRefusal.pending(retryAfterSeconds: 10)) { _ = try await hub.open(url, in: "t1") }
        #expect(try await hub.open(url, in: "t3") == OpenLinkResponse(answer: .noClient))
        hub.reply(ClientRequestReply(id: request.id, answer: .declined), from: strangerRegistration)
        hub.reply(ClientRequestReply(id: "not-it", answer: .declined), from: registration)
        #expect(hub.isPending("t1"))
        hub.reply(ClientRequestReply(id: request.id, answer: .opened), from: registration)
        #expect(try await first == OpenLinkResponse(answer: .opened))
        hub.reply(ClientRequestReply(id: request.id, answer: .declined), from: registration)
    }

    @Test func fiveAMinutePerTerminal() async throws {
        let clock = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
        let hub = ClientRequests(now: { clock.withLock { $0 } })
        for _ in 0..<5 { #expect(try await hub.open(url, in: "t1").answer == .noClient) }
        await #expect(throws: ClientRequestRefusal.rateLimited(retryAfterSeconds: 60)) { _ = try await hub.open(url, in: "t1") }
        #expect(try await hub.open(url, in: "t2").answer == .noClient)
        clock.withLock { $0 += 45 }
        await #expect(throws: ClientRequestRefusal.rateLimited(retryAfterSeconds: 15)) { _ = try await hub.open(url, in: "t1") }
        clock.withLock { $0 += 15 }
        #expect(try await hub.open(url, in: "t1").answer == .noClient)
    }

    @Test func aRefusalIs429RateLimited() async throws {
        let response = try BelfryServer.failure(ClientRequestRefusal.rateLimited(retryAfterSeconds: 12))
        #expect(response.status.code == 429)
        #expect(response.headers.firstValue(named: "Retry-After").map { response.headers.string(of: $0) } == "12")
    }
}

@Suite(.timeLimit(.minutes(1))) struct LocalTierOpenTests {
    let url = "https://example.com/"

    @Test func needsThatTerminalsStatusOrControlSecret() async throws {
        let provider = EchoProvider()
        let hub = ClientRequests()
        let tier = LocalTier(provider: provider, clientRequests: hub)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], exportSecrets: [.status, .control]),
                                                     for: .local("kolo"))
        let other = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"]), for: .local("kolo"))
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's status secret")) {
            _ = try await tier.open(created.id, url: url, secret: nil)
        }
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's status secret")) {
            _ = try await tier.open(created.id, url: url, secret: other.secrets.status.value)
        }
        await #expect(throws: PTYProviderError.notFound("nope")) { _ = try await tier.open("nope", url: url, secret: "x") }
        FakeController().register(on: hub, terminal: created.id, answer: .opened)
        #expect(try await tier.open(created.id, url: url, secret: created.secrets.status.value).answer == .opened)
        #expect(try await tier.open(created.id, url: url, secret: created.secrets.control.value).answer == .opened)
    }

    @Test func refusesABadLinkAndAnEndedTerminal() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"]), for: .local("kolo"))
        let secret = created.secrets.status.value
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "https://u:p@example.com/", "https://example.com/" + String(repeating: "a", count: 2048)] {
            await #expect(throws: PTYProviderError.self) { _ = try await tier.open(created.id, url: bad, secret: secret) }
        }
        #expect(try await tier.open(created.id, url: "HTTPS://EXAMPLE.COM", secret: secret).answer == .noClient)
        try await provider.terminate(created.id, by: .local("kolo"))
        await #expect(throws: PTYProviderError.conflict("terminal \(created.id) has exited")) {
            _ = try await tier.open(created.id, url: url, secret: secret)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct OpenLinkStreamTests {
    /// Over the local tier's socket: a controller that listed `open/1` gets the request and
    /// answers it; an observer never sees it, and it isn't in a later attach's replay.
    @Test func reachesOnlyTheControllerAndNeverTheReplay() async throws {
        let provider = EchoProvider()
        let hub = ClientRequests()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"]), for: .local("kolo"))
        let server = try await LocalSocketServer.start(provider: provider, clientRequests: hub)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let observer = try await client.attach(created.id, role: .observer, replay: nil, secret: nil,
                                               advertisement: ClientAdvertisement(accepts: ["open/1"]))
        let controller = try await client.attach(created.id, role: .controller, replay: nil, secret: nil,
                                                 advertisement: ClientAdvertisement(accepts: ["open/1"], app: "Batty/1.7.0"))
        let url = "https://example.com/oauth?state=s3cret"
        let requester = UnixSocketLocalTierClient(socketPath: server.path, client: "claude")
        async let answer = requester.openLink(created.id, url: url, secret: created.secrets.status.value)

        var request: ClientRequest?
        for try await frame in controller.frames {
            if case .clientRequest(let sent) = frame { request = sent; break }
        }
        #expect(request?.url == url)
        #expect(request?.token == "open/1")
        try await controller.send(.clientReply(ClientRequestReply(id: request?.id ?? "", answer: .opened)))
        #expect(try await answer == OpenLinkResponse(answer: .opened))

        try await controller.send(.input(Data("marker\n".utf8)))
        var observed: [StreamFrame] = []
        for try await frame in observer.frames {
            observed.append(frame)
            if case .output(let bytes) = frame, String(decoding: bytes, as: UTF8.self).contains("marker") { break }
        }
        #expect(!observed.contains { if case .clientRequest = $0 { true } else { false } })

        let later = try await client.attach(created.id, role: .observer, replay: nil, secret: nil)
        var replay = Data()
        for try await frame in later.frames {
            if case .replay(let bytes) = frame { replay += bytes }
            if case .replayEnd = frame { break }
        }
        #expect(String(decoding: replay, as: UTF8.self).contains("marker"))
        #expect(!String(decoding: replay, as: UTF8.self).contains("example.com"))
        await later.close()
        await observer.close()
        await controller.close()
        try await server.stop()
    }

    @Test func aControllerThatListedNothingIsUnsupported() async throws {
        let provider = EchoProvider()
        let hub = ClientRequests()
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"]), for: .local("kolo"))
        let server = try await LocalSocketServer.start(provider: provider, clientRequests: hub)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let controller = try await client.attach(created.id, role: .controller, secret: nil)
        let answer = try await client.openLink(created.id, url: "https://example.com", secret: created.secrets.status.value)
        #expect(answer == OpenLinkResponse(answer: .unsupported, client: "batty"))
        await controller.close()
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct OpenVerbTests {
    let url = "https://example.com/device?code=1234"

    func fixture(_ transport: CLITransport, hub: ClientRequests = ClientRequests()) async throws
        -> (CLIFixture, CreatedTerminal, [String: String]) {
        let fixture = try await CLIFixture.make(transport, clientRequests: hub)
        let created = try await fixture.create()
        return (fixture, created, ["BELFRY_TERMINAL_ID": created.id, "BELFRY_STATUS_SECRET": created.secrets.status.value])
    }

    @Test(arguments: CLITransport.allCases) func exitsZeroOnlyWhenOpened(_ transport: CLITransport) async throws {
        let (fixture, created, env) = try await fixture(transport)
        let controller = FakeController()
        let registration = controller.register(on: fixture.clientRequests, terminal: created.id, answer: .opened)
        let opened = await fixture.run(["open", url], env: env)
        #expect(opened.exitCode == .ok)
        #expect(opened.stdout == "")
        let json = await fixture.run(["open", url, "--json"], env: env)
        #expect(json.stdout == #"{"answer":"opened","token":"open\/1"}"# + "\n")
        #expect(await fixture.run([url], env: env).exitCode == .ok)
        fixture.clientRequests.unregister(registration)

        FakeController().register(on: fixture.clientRequests, terminal: created.id, answer: .declined)
        let declined = await fixture.run(["open", url, "--json"], env: env)
        #expect(declined.exitCode == .failed)
        #expect(declined.stderr == "belfry: the client declined to open the link\n")
        #expect(declined.stdout == #"{"answer":"declined","token":"open\/1"}"# + "\n")
    }

    @Test(arguments: CLITransport.allCases) func everyOtherAnswerExitsOne(_ transport: CLITransport) async throws {
        let (fixture, created, env) = try await fixture(transport, hub: ClientRequests(wait: { _ in }))
        let none = await fixture.run(["open", url], env: env)
        #expect(none.exitCode == .failed)
        #expect(none.stderr == "belfry: no client controls this terminal; open the link here instead\n")

        let old = FakeController()
        let registration = old.register(on: fixture.clientRequests, terminal: created.id, accepts: [], app: "Batty/1.6.0")
        let unsupported = await fixture.run(["open", url, "--json"], env: env)
        #expect(unsupported.exitCode == .failed)
        #expect(unsupported.stderr == "belfry: Batty/1.6.0 can't open links (it lacks open/1); update it, or open the link here\n")
        #expect(unsupported.stdout.contains(#""client":"Batty\/1.6.0""#))
        fixture.clientRequests.unregister(registration)

        FakeController().register(on: fixture.clientRequests, terminal: created.id)
        let silent = await fixture.run(["open", url], env: env)
        #expect(silent.exitCode == .failed)
        #expect(silent.stderr == "belfry: the client didn't answer; open the link here instead\n")
    }

    @Test(arguments: CLITransport.allCases) func refusesWithoutTheSecretAndOverTheRate(_ transport: CLITransport) async throws {
        let (fixture, created, env) = try await fixture(transport)
        let refused = await fixture.run(["open", url], env: ["BELFRY_TERMINAL_ID": created.id])
        #expect(refused.exitCode == .failed)
        #expect(refused.stderr == "belfry: not permitted: this needs the process's status secret\n")
        for _ in 0..<5 { #expect(await fixture.run(["open", url], env: env).exitCode == .failed) }
        let limited = await fixture.run(["open", url], env: env)
        #expect(limited.exitCode == .failed)
        #expect(limited.stderr.hasPrefix("belfry: too many requests for this terminal; retry in "))
    }

    @Test func usageErrorsExitTwo() async throws {
        let (fixture, _, env) = try await fixture(.inProcess)
        #expect(await fixture.run(["open"], env: env).exitCode == .usage)
        #expect(await fixture.run(["open", url, "extra"], env: env).exitCode == .usage)
        let script = await fixture.run(["open", "javascript:alert(1)"], env: env)
        #expect(script.exitCode == .usage)
        #expect(script.stderr == "belfry: only http and https links can be opened\n")
        #expect(await fixture.run(["open", "file:///etc/passwd"], env: env).exitCode == .usage)
        #expect(await fixture.run(["open", "https://a:b@example.com"], env: env).exitCode == .usage)
        #expect(await fixture.run(["open", url]).exitCode == .usage)
    }

    @Test func helpAndCapabilitiesListIt() async throws {
        let fixture = CLIFixture()
        let capabilities = await fixture.run(["capabilities"], socket: false)
        #expect(capabilities.stdout.contains("open "))
        let help = await fixture.run(["help", "open"], socket: false)
        #expect(help.stdout.contains("belfry open <url>"))
        #expect(help.stdout.contains("Exit 0 opened; 1 when it didn't"))
        #expect(Verbs.named("open")?.flags.map(\.name) == ["secret-file"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct BrowserEnvironmentTests {
    @Test func browserNamesTheCLIAndQuotesOnlyWhenItMust() {
        var environment = ["PATH": "/usr/bin:/bin"]
        BelfryHost.addCLI(at: "/opt/belfry/bin/belfry-beta", to: &environment)
        #expect(environment["PATH"] == "/opt/belfry/bin:/usr/bin:/bin")
        #expect(environment["BROWSER"] == "/opt/belfry/bin/belfry-beta")
        #expect(BelfryHost.browserValue("/Applications/Belfry Beta.app/Contents/Helpers/belfry-beta")
            == "'/Applications/Belfry Beta.app/Contents/Helpers/belfry-beta'")
        #expect(BelfryHost.browserValue("/tmp/it's/belfry") == #"'/tmp/it'\''s/belfry'"#)
    }

    @Test func aSpawnedShellHasIt() async throws {
        var environment = ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"]
        BelfryHost.addCLI(at: "/opt/belfry/bin/belfry", to: &environment)
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false, environment: environment,
                                                          homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
        let client = ClientIdentity(deviceName: "test")
        let info = try await provider.create(CreateTerminalRequest(command: #"printf 'B=%s.\n' "$BROWSER"; read x"#), for: client)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        var text = String(decoding: attachment.replay, as: UTF8.self)
        if !text.contains("B=/opt/belfry/bin/belfry.") {
            for await frame in attachment.frames {
                if case .output(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
                if text.contains("B=/opt/belfry/bin/belfry.") { break }
            }
        }
        #expect(text.contains("B=/opt/belfry/bin/belfry."))
        try await provider.terminate(info.id, by: client)
    }
}
#endif
