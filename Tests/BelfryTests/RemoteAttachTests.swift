// RemoteAttachTests.swift

import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

/// Issue 0143: terminal numbers, `belfry disconnect` (release a controller, 4003), and the
/// remote CLI's pieces that don't need a terminal or another machine.
@Suite(.timeLimit(.minutes(1)))
struct RemoteAttachTests {
    func makeProvider() -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    @Test func theWireValuesArePinned() throws {
        #expect(BelfryCloseCode.detached == 4003)
        #expect(BelfryCloseReason.detached == "detached")
        #expect(BelfryEnvironment.terminalNumber == "BELFRY_TERMINAL_NUMBER")
        #expect(BelfryEnvironment.host == "BELFRY_HOST")
        #expect(ServerCapability.terminalNumbers == "terminals.numbers")
        #expect(ServerCapability.terminalRelease == "terminals.release")
        #expect(BelfryLocalPaths.release("t1") == "/v1/local/terminals/t1/release")
    }

    @Test func theNumberRoundTripsAndOlderJSONHasNone() throws {
        let info = TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24,
                                number: 3)
        let data = try BelfryJSON.encoder().encode(info)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data).number == 3)
        let old = #"{"id":"t1","title":"sh","createdAt":"2027-01-15T08:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8)).number == nil)
    }

    @Test func terminalsGetTheLowestFreeNumberAndTheirShellsKnowIt() async throws {
        let provider = makeProvider()
        let batty = ClientIdentity.local("batty")
        let first = try await provider.create(CreateTerminalRequest(command: "cat"), for: batty)
        let second = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: batty)
        let third = try await provider.create(CreateTerminalRequest(command: "cat"), for: batty)
        #expect([first.terminal.number, second.terminal.number, third.terminal.number] == [1, 2, 3])

        // An exited terminal keeps its number until it is forgotten.
        let watcher = try await provider.attach(second.terminal.id, role: .observer, for: batty)
        try await provider.terminate(second.terminal.id, by: batty)
        for await frame in watcher.frames { if case .exited = frame { break } }
        #expect(try await provider.create(CreateTerminalRequest(command: "cat"), for: batty).terminal.number == 4)
        try await provider.forget(second.terminal.id, by: batty)
        #expect(try await provider.create(CreateTerminalRequest(command: "cat"), for: batty).terminal.number == 2)

        // The shell's environment carries it.
        let echo = try await provider.create(CreateTerminalRequest(command: "echo \"n=$BELFRY_TERMINAL_NUMBER\""), for: batty)
        let reader = try await provider.attach(echo.terminal.id, role: .observer, for: batty)
        var output = String(decoding: reader.replay, as: UTF8.self)
        for await frame in reader.frames {
            if case .output(let bytes) = frame { output += String(decoding: bytes, as: UTF8.self) }
            if case .exited = frame { break }
        }
        #expect(output.contains("n=\(echo.terminal.number!)"))
        for terminal in await provider.terminals() where terminal.state == .running {
            try await provider.terminate(terminal.id, by: batty)
        }
    }

    @Test func releasingEndsOnlyTheControllerAndTheTerminalRuns() async throws {
        let provider = makeProvider()
        let batty = ClientIdentity.local("batty")
        let created = try await provider.create(CreateTerminalRequest(command: "cat"), for: batty)
        let id = created.terminal.id
        await #expect(throws: PTYProviderError.conflict("nobody controls terminal \(id)")) { try await provider.releaseControl(id) }
        await #expect(throws: PTYProviderError.notFound("nope")) { try await provider.releaseControl("nope") }

        let controller = try await provider.attach(id, role: .controller, for: batty)
        let observer = try await provider.attach(id, role: .observer, for: .local("kolo"))
        try await provider.releaseControl(id)
        var last: StreamFrame?
        for await frame in controller.frames { last = frame }
        #expect(last == .error(BelfryCloseReason.detached))
        let info = try #require(await provider.terminals().first { $0.id == id })
        #expect(info.state == .running && info.controller == nil && info.controlledBy == nil)
        #expect(info.observerCount == 1 && info.lastControlledAt != nil)
        #expect(await observer.role == .observer)
        // The ended stream's own detach is a no-op, and a new controller can attach.
        await controller.detach()
        #expect(try await provider.attach(id, role: .controller, for: batty).role == .controller)
        try await provider.terminate(id, by: batty)
    }

    @Test func theLocalTierChecksTheControlSecretOnCreatorOnly() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider)
        let open = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        _ = try await provider.attach(open.id, role: .controller, for: .local("batty"))
        try await tier.releaseControl(open.id, by: .local("kolo"), secret: nil)
        #expect(await provider.info(open.id)?.controller == nil)

        let guarded = try await provider.create(CreateTerminalRequest(controllerPolicy: .creatorOnly), for: .local("batty"))
        _ = try await provider.attach(guarded.id, role: .controller, for: .local("batty"))
        await #expect(throws: (any Error).self) {
            try await tier.releaseControl(guarded.id, by: .local("kolo"), secret: nil)
        }
        #expect(await provider.info(guarded.id)?.controller == "batty")
        try await tier.releaseControl(guarded.id, by: .local("batty"), secret: guarded.secrets.control.value)
        #expect(await provider.info(guarded.id)?.controller == nil)
    }

    @Test func theCLIDisconnectsTheTerminalItRunsIn() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        _ = try await provider.attach(created.id, role: .controller, for: .local("batty"))
        let context = CLIContext(environment: [BelfryEnvironment.terminalID: created.id],
                                 connect: { _, client in InProcessLocalTierClient(tier: LocalTier(provider: provider), client: client) })
        let result = await BelfryCLI.run(["disconnect"], context: context)
        #expect(result.exitCode == .ok, "\(result.stderr)")
        #expect(await provider.info(created.id)?.controller == nil)

        let again = await BelfryCLI.run(["disconnect"], context: context)
        #expect(again.exitCode == .failed)
        #expect(again.stderr.contains("nobody controls"))
    }

    @Test func remoteVerbsNeedTheRemoteRunnerAndDetachedNeedsHost() async throws {
        let context = CLIContext(environment: [:])
        let attach = await BelfryCLI.run(["attach", "--new"], context: context)
        #expect(attach.exitCode == .failed && attach.stderr.contains("needs macOS"))
        let list = await BelfryCLI.run(["list", "--detached"], context: context)
        #expect(list.exitCode == .usage && list.stderr.contains("--detached needs --host"))
    }

    @Test func theCapabilitiesFollowTheProvider() {
        let shell = BelfryServer.features(of: makeProvider())
        #expect(shell.contains(ServerCapability.terminalNumbers) && shell.contains(ServerCapability.terminalRelease))
        let echo = BelfryServer.features(of: EchoProvider())
        #expect(!echo.contains(ServerCapability.terminalNumbers) && echo.contains(ServerCapability.terminalRelease))
        #if os(macOS)
        let older = BelfryServer.features(of: ForgetfulProvider(base: EchoProvider()))
        #expect(!older.contains(ServerCapability.terminalRelease))
        #endif
    }

    // MARK: - CLI pieces

    @Test func theEscapeDetachesOnlyAtTheStartOfALine() {
        var escape = DetachEscape()
        #expect(escape.feed(Array("~.".utf8)) == .detach([]))

        escape = DetachEscape()
        #expect(escape.feed(Array("ls\r~.".utf8)) == .detach(Array("ls\r".utf8)))

        escape = DetachEscape()
        #expect(escape.feed(Array("a~.".utf8)) == .send(Array("a~.".utf8)))

        escape = DetachEscape()
        #expect(escape.feed(Array("~~".utf8)) == .send(Array("~".utf8)))
        #expect(escape.feed(Array(".".utf8)) == .send(Array(".".utf8)))

        // Split across reads, and `~` then something else sends both.
        escape = DetachEscape()
        #expect(escape.feed(Array("~".utf8)) == .send([]))
        #expect(escape.feed(Array(".".utf8)) == .detach([]))
        escape = DetachEscape()
        #expect(escape.feed(Array("~x".utf8)) == .send(Array("~x".utf8)))
        #expect(escape.feed(Array("\n~.".utf8)) == .detach(Array("\n".utf8)))
    }

    @Test func addressesBecomeHTTPSURLsWithTheAPIPort() throws {
        #expect(try HostAddress.url("yoyo", defaultPort: 7622).absoluteString == "https://yoyo:7622")
        #expect(try HostAddress.url("yoyo.tail.ts.net:7632", defaultPort: 7622).absoluteString == "https://yoyo.tail.ts.net:7632")
        #expect(try HostAddress.url("https://100.64.0.1", defaultPort: 7632).absoluteString == "https://100.64.0.1:7632")
        #expect(try HostAddress.url("[fd7a::1]:7622", defaultPort: 7632).absoluteString == "https://[fd7a::1]:7622")
        #expect(throws: UsageError("only https addresses: http://yoyo")) { try HostAddress.url("http://yoyo", defaultPort: 7622) }
        #expect(throws: UsageError("no address")) { try HostAddress.url(" ", defaultPort: 7622) }
    }

    @Test func hostsAreSavedPrivatelyAndResolveByNameOrDefault() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-cli-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BelfryClientStore(folder: folder)
        #expect(try store.hosts() == PairedHosts())
        #expect(throws: CLIFailure.self) { try PairedHosts().resolve(nil, cli: "belfry") }

        let when = Date(timeIntervalSince1970: 1_800_000_000)
        try store.updateHosts { hosts in
            hosts.upsert(PairedHost(name: "yoyo", url: URL(string: "https://yoyo:7622")!, keyHash: "aa", pairedAt: when))
            hosts.upsert(PairedHost(name: "diane", url: URL(string: "https://diane:7622")!, keyHash: "bb", pairedAt: when))
        }
        var hosts = try store.hosts()
        #expect(hosts.defaultHost == "yoyo")
        #expect(try hosts.resolve(nil, cli: "belfry").name == "yoyo")
        #expect(try hosts.resolve("diane", cli: "belfry").keyHash == "bb")
        #expect(throws: CLIFailure.self) { try hosts.resolve("nope", cli: "belfry") }
        let file = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("hosts.json").path)
        #expect((file[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let dir = try FileManager.default.attributesOfItem(atPath: folder.path)
        #expect((dir[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        hosts.defaultHost = nil
        #expect(throws: UsageError.self) { try hosts.resolve(nil, cli: "belfry") }
        #expect(RemoteVerbs.store(variant: .prod, environment: ["BELFRY_CLI_HOME": folder.path]).folder.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(RemoteVerbs.store(variant: .beta, environment: ["BELFRY_CLIENT_HOME": folder.path]).folder.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(BelfryClientStore.folderName(for: .prod) == "co.sstools.Belfry.client")
        #expect(BelfryClientStore.folderName(for: .beta) == "co.sstools.Belfry.beta.client")
    }

    @Test func numbersAndIdsSelectTerminalsAndTheTableIsByNumber() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let terminals = [
            TerminalInfo(id: "bbb", title: "vim", createdAt: now, columns: 80, rows: 24, controller: "air", number: 2),
            TerminalInfo(id: "aaa", title: "zsh", createdAt: now, columns: 80, rows: 24, number: 1),
        ]
        #expect(try TerminalSelector.find("2", in: terminals, host: "yoyo").id == "bbb")
        #expect(try TerminalSelector.find("aaa", in: terminals, host: "yoyo").number == 1)
        #expect(throws: CLIFailure.self) { try TerminalSelector.find("9", in: terminals, host: "yoyo") }
        let lines = TerminalSelector.table(terminals, now: now).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[1].hasPrefix("1\taaa\tdetached\t-\t0\t"))
        #expect(lines[2].hasPrefix("2\tbbb\tcontrolled\tair\t0\t"))
        #expect(TerminalSelector.table([], now: now) == "")
    }
}

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity

/// The 4003 close a released controller gets, over the wire.
@Suite(.timeLimit(.minutes(1)))
struct RemoteDetachWireTests {
    @Test func aReleasedControllerStreamEndsWith4003AndObserversStay() async throws {
        let identity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [identity]) { server in
            let client = server.client(identity)
            let created = try await client.create(CreateTerminalRequest())
            let controller = FrameReader(client.stream(created.id, role: .controller))
            #expect(try await controller.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await controller.next() == .replayEnd)
            _ = try await controller.next()
            let observer = FrameReader(client.stream(created.id, role: .observer))
            #expect(try await observer.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()

            try await server.provider.releaseControl(created.id)
            #expect(try await controller.next() == .error(BelfryCloseReason.detached))
            await #expect(throws: BelfryStreamEnd.closed(code: BelfryCloseCode.detached, reason: BelfryCloseReason.detached)) {
                _ = try await controller.next()
            }
            #expect(BelfryStreamEnd.closed(code: 4003, reason: "detached").shouldReconnect == false)
            let info = try #require(try await client.terminals().first)
            #expect(info.state == .running && info.controller == nil && info.observerCount == 1)
            #expect(try await client.info().offers(ServerCapability.terminalRelease))
        }
    }
}
#endif
