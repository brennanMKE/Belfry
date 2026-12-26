// CLITests.swift

import BelfryCLIKit
import BelfryProtocol
@testable import BelfryServer
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import Synchronization
import Testing

/// Never returns; ends with `CancellationError` when its task is cancelled. Stands in for a
/// timer that must not fire.
@Sendable func never(_: Duration) async throws {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    await withTaskCancellationHandler {
        for await _ in stream {}
    } onCancel: {
        continuation.finish()
    }
    throw CancellationError()
}

enum CLITransport: String, CaseIterable, Sendable {
    case inProcess
    case socket
}

/// One server and the CLI pointed at it: in-process, or a `BelfryLocalServer` on a Unix socket
/// reached with `UnixSocketLocalTierClient`.
final class CLIFixture: Sendable {
    let provider: EchoProvider
    let server: LocalSocketServer?
    let clientRequests: ClientRequests
    let documents: DocumentStore?
    let runs: RunStore?
    let createOnce = CreateOnce()
    var tier: LocalTier {
        LocalTier(provider: provider, clientRequests: clientRequests, documents: documents, runs: runs, createOnce: createOnce)
    }
    let written = Mutex<[String: Data]>([:])
    /// What the CLI wrote to a person (`CLIContext.write`): prompts and what it showed first.
    let prompted = Mutex("")
    let attached: AsyncStream<String>
    let attachedSink: AsyncStream<String>.Continuation

    init(provider: EchoProvider = EchoProvider(), server: LocalSocketServer? = nil,
         clientRequests: ClientRequests = ClientRequests(), documents: DocumentStore? = nil, runs: RunStore? = nil) {
        self.provider = provider
        self.server = server
        self.clientRequests = clientRequests
        self.documents = documents
        self.runs = runs
        (attached, attachedSink) = AsyncStream.makeStream()
    }

    /// With `projects`, a document store that takes only Projects in `belfry.projects` and a run
    /// store that reads it, as belfry-host has.
    static func make(_ transport: CLITransport, provider: EchoProvider = EchoProvider(), clientRequests: ClientRequests = ClientRequests(),
                     documents: DocumentStore? = nil, projects: Bool = false) async throws -> CLIFixture {
        let documents = projects ? try DocumentStore(folder: nil, checks: DocumentStore.standardChecks) : documents
        let runs = projects ? try RunStore(url: nil, provider: provider, limiter: TerminalLimiter(), documents: documents) : nil
        switch transport {
        case .inProcess: return CLIFixture(provider: provider, clientRequests: clientRequests, documents: documents, runs: runs)
        case .socket:
            return CLIFixture(provider: provider,
                              server: try await LocalSocketServer.start(provider: provider, clientRequests: clientRequests,
                                                                        documents: documents, runs: runs),
                              clientRequests: clientRequests, documents: documents, runs: runs)
        }
    }

    /// `interactive` stands in for a person at a terminal who types `answers`, one per question.
    func run(_ arguments: [String], env: [String: String] = [:], socket: Bool = true, stdin: String = "",
             files: [String: String] = [:], sleep: @escaping @Sendable (Duration) async throws -> Void = never,
             now: @escaping @Sendable () -> Date = { Date() }, interactive: Bool = false, answers: [String] = [],
             currentDirectory: String = "/tmp",
             wrap: (@Sendable (any LocalTierClient) -> any LocalTierClient)? = nil) async -> CLIOutput {
        var environment = env
        if socket, environment["BELFRY_SOCKET"] == nil { environment["BELFRY_SOCKET"] = server?.path ?? "/tmp/belfry-test.sock" }
        let tier = tier
        let sink = attachedSink
        let server = server
        let typed = Mutex(answers)
        let context = CLIContext(
            environment: environment,
            readStandardInput: { Data(stdin.utf8) },
            readFile: { path in
                guard let text = files[path] else { throw CocoaError(.fileNoSuchFile) }
                return Data(text.utf8)
            },
            writePrivateFile: { [self] path, data in self.written.withLock { $0[path] = data } },
            sleep: sleep,
            connect: { path, client in
                let base: any LocalTierClient = server == nil
                    ? InProcessLocalTierClient(tier: tier, client: client, attached: sink)
                    : AnnouncingLocalTierClient(base: UnixSocketLocalTierClient(socketPath: path, client: client), attached: sink)
                return wrap?(base) ?? base
            },
            now: now,
            isInteractive: { interactive },
            write: { [self] text in self.prompted.withLock { $0 += text } },
            readLine: { typed.withLock { $0.isEmpty ? nil : $0.removeFirst() } },
            currentDirectory: { currentDirectory })
        return await BelfryCLI.run(arguments, context: context)
    }

    /// Creates a terminal as `client` and returns it with its secrets.
    func create(client: String = "kolo", policy: ControllerPolicy = .any, labels: [String: String] = [:],
                tags: [String] = []) async throws -> CreatedTerminal {
        try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], displayName: "claude", labels: labels,
                                                          controllerPolicy: policy, tags: tags), for: .local(client))
    }

    func info(_ id: String) async -> TerminalInfo? { await provider.info(id) }
}

@Suite struct CLIArgumentTests {
    let flags = [FlagSpec("label", value: "k=v", repeats: true, ""), FlagSpec("cwd", value: "dir", ""), FlagSpec("enter", "")]

    @Test func parsesFlagsPositionalsAndRest() throws {
        let parsed = try ArgumentParser.parse(["t1", "--label", "a=1", "--label=b=2", "--enter", "--cwd", "/tmp", "--", "ls", "-la"],
                                              flags: flags)
        #expect(parsed.positionals == ["t1"])
        #expect(parsed.all("label") == ["a=1", "b=2"])
        #expect(parsed.value("cwd") == "/tmp")
        #expect(parsed.has("enter"))
        #expect(parsed.rest == ["ls", "-la"])
        #expect(parsed.sawSeparator)
    }

    @Test func refusesUnknownMissingAndRepeatedFlags() {
        #expect(throws: UsageError("unknown flag --secret")) { try ArgumentParser.parse(["--secret", "x"], flags: flags) }
        #expect(throws: UsageError("unknown flag -x")) { try ArgumentParser.parse(["-x"], flags: flags) }
        #expect(throws: UsageError("--cwd needs <dir>")) { try ArgumentParser.parse(["--cwd"], flags: flags) }
        #expect(throws: UsageError("--cwd given twice")) { try ArgumentParser.parse(["--cwd", "a", "--cwd", "b"], flags: flags) }
        #expect(throws: UsageError("--enter takes no value")) { try ArgumentParser.parse(["--enter=1"], flags: flags) }
    }

    @Test func helpSwitchAndNumbersAreNotFlags() throws {
        #expect(try ArgumentParser.parse(["-h"], flags: flags).has("help"))
        #expect(try ArgumentParser.parse(["-9"], flags: flags).positionals == ["-9"])
    }

    @Test func stripsEscapes() {
        #expect(ANSI.strip("\u{1B}[1;32mok\u{1B}[0m\r\nnext\rx\u{07}") == "ok\nnextx")
        #expect(ANSI.strip("\u{1B}]0;title\u{07}a\u{1B}]2;t\u{1B}\\b\u{1B}(Bc\u{1B}=d") == "abcd")
    }
}

@Suite(.timeLimit(.minutes(1))) struct CLIDocumentationTests {
    let fixture = CLIFixture()

    @Test func capabilitiesListEveryVerbBriefly() async throws {
        let text = await fixture.run(["capabilities"], socket: false)
        #expect(text.exitCode == .ok)
        #expect(text.stdout.split(separator: "\n").count < 47)
        for verb in ["list", "info", "create", "output", "send", "wait", "attention", "status", "label", "signal", "close", "forget", "context"] {
            #expect(text.stdout.contains("\n\(verb) "))
        }
        let json = await fixture.run(["capabilities", "--json"], socket: false)
        let verbs = try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [[String: Any]]
        let wait = try #require(verbs?.first { $0["name"] as? String == "wait" })
        #expect(Set(wait.keys) == ["name", "summary", "usage", "flags", "examples", "changes"])
        let flagNames = (wait["flags"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        #expect(flagNames == ["exit", "attention", "match", "quiet", "label", "tag", "all", "timeout"])
        #expect(verbs?.first { $0["name"] as? String == "send" }?["changes"] as? Bool == true)
    }

    @Test func helpCoversEveryFlag() async {
        for verb in Verbs.all {
            let viaHelp = await fixture.run(["help", verb.name], socket: false)
            let viaFlag = await fixture.run([verb.name, "--help"], socket: false)
            #expect(viaHelp.exitCode == .ok)
            #expect(viaHelp.stdout == viaFlag.stdout)
            for flag in verb.flags { #expect(viaHelp.stdout.contains("--\(flag.name)")) }
            #expect(viaHelp.stdout.contains("examples:"))
        }
        #expect(await fixture.run(["help", "nope"], socket: false).exitCode == .usage)
        #expect(await fixture.run(["nope"], socket: false).exitCode == .usage)
        #expect(await fixture.run([], socket: false).exitCode == .usage)
    }

    @Test func versionFlagsPrintTheVersion() async {
        for flag in ["--version", "-v"] {
            let output = await fixture.run([flag], socket: false)
            #expect(output.exitCode == .ok)
            #expect(output.stdout == "belfry \(BelfryVersion.string)\n")
        }
        #expect(await fixture.run(["capabilities"], socket: false).stdout.contains("--version"))
    }

    @Test func contextNamesTheCLIAndTheCallersOwnID() async throws {
        let plain = await fixture.run(["context"], socket: false)
        #expect(plain.stdout.contains("`belfry capabilities`"))
        #expect(plain.stdout.contains("belfry attention --level question"))
        #expect(plain.stdout.contains("`belfry project list|show|add|edit|remove|open|status|end`"))
        #expect(!plain.stdout.contains("Your own process"))
        let mine = await fixture.run(["context", "--json"], env: ["BELFRY_TERMINAL_ID": "t7"], socket: false)
        let object = try JSONSerialization.jsonObject(with: Data(mine.stdout.utf8)) as? [String: String]
        #expect(object?["text"]?.contains("Your own process is t7.") == true)
        #expect(object?["text"]?.contains("`belfry create --as-parent -- <argv>`") == true)
        #expect(object?["text"]?.contains("so nested agents work") == true)
        #expect(!plain.stdout.contains("--as-parent"))
    }

    @Test func needsASocketInAFolderOfItsOwn() async {
        let shared = await BelfryCLI.run(["list", "--socket", "/tmp/nowhere.sock"], context: CLIContext(environment: [:]))
        #expect(shared.exitCode == .failed)
        #expect(shared.stderr.contains("its folder must be yours"))
        #expect(await fixture.run(["list"], env: ["BELFRY_CLIENT": "Not Valid"]).exitCode == .usage)
    }
}

/// The entry point picks the variant: its name in every text and its own default socket.
@Suite(.timeLimit(.minutes(1))) struct CLIVariantTests {
    func run(_ arguments: [String], variant: BelfryVariant, env: [String: String] = [:]) async -> (CLIOutput, [String]) {
        let tier = LocalTier(provider: EchoProvider())
        let paths = Mutex<[String]>([])
        let (_, sink) = AsyncStream<String>.makeStream()
        let context = CLIContext(environment: env, variant: variant, connect: { path, client in
            paths.withLock { $0.append(path) }
            return InProcessLocalTierClient(tier: tier, client: client, attached: sink)
        })
        let output = await BelfryCLI.run(arguments, context: context)
        return (output, paths.withLock { $0 })
    }

    @Test func eachBuildDefaultsToItsOwnSocket() async {
        let (prod, prodPaths) = await run(["list"], variant: .prod)
        #expect(prod.exitCode == .ok)
        #expect(prodPaths == [BelfryVariant.prod.socketPath])
        let (beta, betaPaths) = await run(["list"], variant: .beta)
        #expect(beta.exitCode == .ok)
        #expect(betaPaths == [BelfryVariant.beta.socketPath])
        #expect(betaPaths != prodPaths)
        let (_, fromEnv) = await run(["list"], variant: .beta, env: ["BELFRY_SOCKET": "/tmp/x/b.sock"])
        #expect(fromEnv == ["/tmp/x/b.sock"])
        let (_, fromFlag) = await run(["list", "--socket", "/tmp/y/b.sock"], variant: .beta, env: ["BELFRY_SOCKET": "/tmp/x/b.sock"])
        #expect(fromFlag == ["/tmp/y/b.sock"])
        let (_, empty) = await run(["list"], variant: .beta, env: ["BELFRY_SOCKET": ""])
        #expect(empty == [BelfryVariant.beta.socketPath])
    }

    @Test func theBetaBuildNamesItself() async throws {
        let (capabilities, _) = await run(["capabilities"], variant: .beta)
        #expect(capabilities.stdout.hasPrefix("belfry-beta: drive"))
        #expect(capabilities.stdout.contains("`belfry-beta help <verb>`"))
        #expect(capabilities.stdout.contains(BelfryVariant.beta.socketPath))
        #expect(capabilities.stdout.contains("default belfry)"))
        let (help, _) = await run(["help", "wait"], variant: .beta)
        #expect(help.stdout.hasPrefix("usage: belfry-beta wait"))
        #expect(help.stdout.contains("  belfry-beta wait t3 --exit"))
        #expect(!help.stdout.contains("belfry wait"))
        let (context, _) = await run(["context"], variant: .beta)
        #expect(context.stdout.contains("the `belfry-beta` CLI"))
        #expect(context.stdout.contains("`belfry-beta attention --level question"))
        #expect(!context.stdout.contains("`belfry "))
        let (json, _) = await run(["capabilities", "--json"], variant: .beta)
        #expect(json.stdout.contains("belfry-beta list --label"))
        let (bad, _) = await run(["nope"], variant: .beta)
        #expect(bad.stderr == "belfry-beta: unknown verb nope; run `belfry-beta capabilities`\n")
        let (prod, _) = await run(["help", "wait"], variant: .prod)
        #expect(prod.stdout.hasPrefix("usage: belfry wait"))
    }

    /// Batty compares this line with the CLI manifest's version (issue 0159): exactly one line,
    /// `<cli> X.Y.Z`, nothing on stderr, whatever the environment.
    @Test(arguments: [BelfryVariant.prod, .beta]) func versionIsOneParseableLine(_ variant: BelfryVariant) async throws {
        let name = variant == .prod ? "belfry" : "belfry-beta"
        #expect(BelfryVersion.string.wholeMatch(of: /\d+\.\d+\.\d+/) != nil)
        for env in [[:], ["BELFRY_SOCKET": "/tmp/x/b.sock"], ["BELFRY_TERMINAL_ID": "t1"]] {
            for flag in ["--version", "-v"] {
                let (output, paths) = await run([flag], variant: variant, env: env)
                #expect(output.exitCode == .ok)
                #expect(output.stdout == "\(name) \(BelfryVersion.string)\n")
                #expect(output.stdout.wholeMatch(of: /belfry(-beta)? \d+\.\d+\.\d+\n/) != nil)
                #expect(output.stderr.isEmpty)
                #expect(paths.isEmpty)
            }
        }
    }
}

/// Every verb runs twice: in-process, and over a real local-tier Unix socket with the real client.
@Suite(.timeLimit(.minutes(1))) struct CLIVerbTests {
    @Test(arguments: CLITransport.allCases) func createSpawnsVerbatimAndNeverPrintsSecrets(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let result = await fixture.run(
            ["create", "--label", "role=build", "--display", "make", "--controller", "creator-only", "--cwd", "/src",
             "--env", "A=1", "--env-inherit", "--export-secret", "control", "--secrets-file", "/s/t.json", "--", "make", "-j", "test"],
            env: ["BELFRY_CLIENT": "kolo", "HOME": "/Users/me", "BELFRY_STATUS_SECRET": "parent-status",
                  "BELFRY_CONTROL_SECRET": "parent-control", "BELFRY_TERMINAL_ID": "t0"])
        #expect(result.exitCode == .ok, "\(result.stderr)")
        let id = result.stdout.trimmingCharacters(in: .newlines)
        let info = try #require(await fixture.info(id))
        #expect(info.creator == .local(client: "kolo"))
        #expect(info.labels == ["role": "build"])
        #expect(info.controllerPolicy == .creatorOnly)
        #expect(info.command == "make")
        #expect(info.workingDirectory == "/src")

        let request = try #require(await fixture.provider.localRequests.last)
        #expect(request.arguments == ["make", "-j", "test"])
        #expect(request.exportSecrets == [.control])
        #expect(request.environment["A"] == "1")
        #expect(request.environment["HOME"] == "/Users/me")
        #expect(request.environment["BELFRY_STATUS_SECRET"] == nil)
        #expect(request.environment["BELFRY_CONTROL_SECRET"] == nil)
        #expect(request.environment["BELFRY_TERMINAL_ID"] == nil)
        #expect(!"\(request)".contains("/Users/me"))
        #expect(!String(reflecting: request).contains("test"))

        let secrets = try #require(await fixture.provider.secrets(for: id))
        let file = try #require(fixture.written.withLock { $0["/s/t.json"] })
        #expect(try BelfryJSON.decoder().decode(ProcessSecrets.self, from: file) == secrets)

        let json = await fixture.run(["create", "--json", "--", "sh"], env: ["BELFRY_CLIENT": "kolo"])
        #expect(!json.stdout.contains("secret"))
        let created = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(json.stdout.utf8))
        let createdSecrets = try #require(await fixture.provider.secrets(for: created.id))
        #expect(!json.stdout.contains(createdSecrets.status.value))
        #expect(!json.stdout.contains(createdSecrets.control.value))
        #expect(created.command == "sh")
        #expect(await fixture.provider.localRequests.last?.environment == [:])

        #expect(await fixture.run(["create", "--", ""]).exitCode == .usage)
        #expect(await fixture.run(["create"]).exitCode == .usage)
        #expect(await fixture.run(["create", "--label", "Bad=1", "--", "sh"]).exitCode == .usage)
        #expect(await fixture.run(["create", "--controller", "me", "--", "sh"]).exitCode == .usage)
    }

    @Test(arguments: CLITransport.allCases) func listFiltersAndInfoDefaultsToOwnID(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let build = try await fixture.create(client: "kolo", labels: ["role": "build", "task": "1"])
        let review = try await fixture.create(client: "batty", labels: ["role": "review"])

        let all = await fixture.run(["list"], now: { build.createdAt.addingTimeInterval(125) })
        #expect(all.stdout.hasPrefix("ID\tSTATE\tKIND\tCREATOR\tCLIENT\tATTENTION\tIDLE\tTITLE\tDESCRIPTION\tLABELS\tTAGS\n"))
        #expect(all.stdout.contains("\(build.id)\trunning\tterminal\tlocal:kolo\tkolo\tnone\t2m\tclaude\t-\trole=build,task=1\t-\n"))

        let filtered = await fixture.run(["list", "--label", "role=build", "--label", "task=1", "--json"])
        let terminals = try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(filtered.stdout.utf8))
        #expect(terminals.map(\.id) == [build.id])
        let byCreator = await fixture.run(["list", "--creator", "batty", "--json"])
        #expect(try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(byCreator.stdout.utf8)).map(\.id) == [review.id])
        #expect(await fixture.run(["list", "--kind", "pipe"]).stdout == "")
        #expect(await fixture.run(["list", "--kind", "socket"]).exitCode == .usage)

        let mine = await fixture.run(["info"], env: ["BELFRY_TERMINAL_ID": build.id])
        #expect(mine.stdout.contains("id: \(build.id)\n"))
        #expect(mine.stdout.contains("creator: local:kolo\n"))
        #expect(mine.stdout.contains("labels: role=build,task=1\n"))
        let json = await fixture.run(["info", review.id, "--json"])
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        #expect(object["id"] as? String == review.id)
        #expect(object["secrets"] == nil)
        #expect((object["creator"] as? [String: String])?["client"] == "batty")

        let missing = await fixture.run(["info", "nope"])
        #expect(missing.exitCode == .notFound)
        #expect(missing.stderr == "belfry: no terminal nope\n")
        #expect(await fixture.run(["info"]).exitCode == .usage)
    }

    @Test(arguments: CLITransport.allCases) func sendWaitsForTheAckAndOutputShowsPlainText(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        let sent = await fixture.run(["send", created.id, "\u{1B}[1mhello\u{1B}[0m", "--enter", "--json"])
        #expect(sent.exitCode == .ok)
        #expect(sent.stdout == #"{"bytes":14,"id":"\#(created.id)"}"# + "\n")
        #expect(await fixture.run(["send", "--stdin"], env: ["BELFRY_TERMINAL_ID": created.id], stdin: "\na\nb\nc\n").exitCode == .ok)
        #expect(await fixture.run(["send", created.id, "--", "-n"]).exitCode == .ok)

        let output = await fixture.run(["output", created.id])
        #expect(output.stdout == "hello\na\nb\nc\n-n\n")
        #expect(await fixture.run(["output", created.id, "--lines", "2"]).stdout == "c\n-n\n")
        let raw = await fixture.run(["output", created.id, "--raw"]).stdout
        #expect(Array(raw.utf8).starts(with: Array("\u{1B}[1mhello\u{1B}[0m\r\na".utf8)))
        let json = await fixture.run(["output", created.id, "--json", "--lines", "1"])
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "state", "truncated", "text"])
        #expect(object["id"] as? String == created.id && object["text"] as? String == "-n" && object["truncated"] as? Bool == true)

        #expect(await fixture.run(["send", "nope", "x"]).exitCode == .notFound)
        #expect(await fixture.run(["send"]).exitCode == .usage)
    }

    @Test(arguments: CLITransport.allCases) func sendIfUncontrolledLeavesAnotherClientInControl(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        let id = created.id
        #expect(await fixture.run(["send", id, "one", "--if-uncontrolled", "--json"]).stdout == #"{"bytes":3,"id":"\#(id)"}"# + "\n")

        let air = ClientIdentity(deviceName: "Air", keyHash: "aa")
        let tab = try await fixture.provider.attach(id, role: .controller, for: air)
        let refused = await fixture.run(["send", id, "two", "--if-uncontrolled"])
        #expect(refused.exitCode == .controlled && refused.stdout.isEmpty)
        #expect(refused.stderr == "belfry: terminal \(id) is controlled by another client; nothing was typed\n")
        let json = await fixture.run(["send", id, "two", "--if-uncontrolled", "--json"])
        #expect(json.exitCode == .controlled)
        #expect(json.stdout == #"{"bytes":0,"controlled":true,"controlledBy":{"deviceName":"Air","keyHash":"aa","type":"device"},"id":"\#(id)"}"# + "\n")
        #expect(await tab.role == .controller)
        #expect(await fixture.provider.info(id)?.controller == "Air")
        #expect(await fixture.run(["output", id]).stdout == "one\n")

        await tab.detach()
        #expect(await fixture.run(["send", id, "three", "--if-uncontrolled"]).exitCode == .ok)
        #expect(await fixture.run(["output", id]).stdout == "onethree\n")
        #expect(await fixture.run(["send", "nope", "x", "--if-uncontrolled"]).exitCode == .notFound)
    }

    /// `kolo` typing from one place mustn't take control from `kolo` in another (issue 0243).
    @Test func sendIfUncontrolledLeavesTheSameClientsOtherStreamInControl() async throws {
        let fixture = try await CLIFixture.make(.socket)
        let id = try await fixture.create().id
        let other = UnixSocketLocalTierClient(socketPath: try #require(fixture.server).path, client: "belfry")
        let held = try await other.attach(id, role: .controller, secret: nil)
        #expect(await fixture.run(["send", id, "x", "--if-uncontrolled"], env: ["BELFRY_CLIENT": "belfry"]).exitCode == .controlled)
        await held.close()
    }

    /// A server that doesn't list the capability would ignore the condition and take control.
    @Test(arguments: CLITransport.allCases) func sendIfUncontrolledNeedsAServerThatHonoursIt(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport, provider: EchoProvider(conditionalAttach: false))
        let id = try await fixture.create().id
        let refused = await fixture.run(["send", id, "x", "--if-uncontrolled"])
        #expect(refused.exitCode == .failed)
        #expect(refused.stderr == "belfry: the server lacks stream.ifUncontrolled\n")
        #expect(await fixture.provider.info(id)?.lastControlledBy == nil)
        #expect(await fixture.run(["output", id]).stdout.isEmpty)
        #expect(await fixture.run(["send", id, "x"]).exitCode == .ok)
    }

    @Test(arguments: CLITransport.allCases) func creatorOnlyInputNeedsTheCreatorAndItsControlSecret(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create(client: "kolo", policy: .creatorOnly)
        let control = created.secrets.control.value
        let status = created.secrets.status.value

        let anonymous = await fixture.run(["send", created.id, "x"], env: ["BELFRY_CLIENT": "kolo"])
        #expect(anonymous.exitCode == .failed)
        #expect(anonymous.stderr == "belfry: not permitted: this needs the process's control secret\n")
        let statusOnly = await fixture.run(["send", created.id, "x"], env: ["BELFRY_CLIENT": "kolo", "BELFRY_STATUS_SECRET": status])
        #expect(statusOnly.exitCode == .failed)
        #expect(!statusOnly.stderr.contains(status))
        let impostor = await fixture.run(["send", created.id, "x"], env: ["BELFRY_CLIENT": "batty", "BELFRY_CONTROL_SECRET": control])
        #expect(impostor.stderr == "belfry: not permitted: only the creator of this process may control it\n")
        #expect(!impostor.stderr.contains(control))

        #expect(await fixture.run(["send", created.id, "ok"], env: ["BELFRY_CLIENT": "kolo", "BELFRY_CONTROL_SECRET": control]).exitCode == .ok)
        let fromFile = await fixture.run(["send", created.id, "!", "--secret-file", "/s/t.json"], env: ["BELFRY_CLIENT": "kolo"],
                                         files: ["/s/t.json": String(decoding: try BelfryJSON.encoder().encode(created.secrets), as: UTF8.self)])
        #expect(fromFile.exitCode == .ok)
        let bare = await fixture.run(["send", created.id, "?", "--secret-file", "/s/c"], env: ["BELFRY_CLIENT": "kolo"],
                                     files: ["/s/c": control + "\n"])
        #expect(bare.exitCode == .ok)
        #expect(await fixture.run(["output", created.id]).stdout == "ok!?\n")
        #expect(await fixture.run(["send", created.id, "x", "--secret-file", "/missing"]).exitCode == .failed)
    }

    @Test(arguments: CLITransport.allCases) func attentionAndStatusUseTheStatusSecret(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        let env = ["BELFRY_TERMINAL_ID": created.id, "BELFRY_STATUS_SECRET": created.secrets.status.value]

        let refused = await fixture.run(["attention", "--level", "question"], env: ["BELFRY_TERMINAL_ID": created.id])
        #expect(refused.exitCode == .failed)
        #expect(refused.stderr == "belfry: not permitted: this needs the process's status secret\n")
        let other = try await fixture.create()
        #expect(await fixture.run(["attention", other.id, "--level", "question"], env: env).exitCode == .failed)

        let asked = await fixture.run(["attention", "--level", "approval", "--reason", "push?", "--json"], env: env)
        #expect(asked.stdout == #"{"level":"approval","reason":"push?"}"# + "\n")
        #expect(await fixture.info(created.id)?.attention == TerminalAttention(level: .approval, reason: "push?"))
        #expect(await fixture.run(["attention", "--level", "urgent"], env: env).exitCode == .usage)
        #expect(await fixture.run(["attention"], env: env).exitCode == .usage)

        let set = await fixture.run(["status", "--schema", "agora.agent/1", "--set", "-"], env: env, stdin: #"{"state":"idle"}"#)
        #expect(set.exitCode == .ok)
        #expect(await fixture.info(created.id)?.status == TerminalStatus(schema: "agora.agent/1", body: #"{"state":"idle"}"#))
        #expect(await fixture.run(["status"], env: env).stdout == "agora.agent/1\n{\"state\":\"idle\"}\n")
        #expect(await fixture.run(["status", "--set", "/b"], env: env, files: ["/b": "x"]).exitCode == .usage)
        #expect(await fixture.run(["status", "--schema", "s", "--set", "/b"], env: env, files: ["/b": "x"]).exitCode == .ok)
        #expect(await fixture.run(["status", "--clear"], env: env).exitCode == .ok)
        #expect(await fixture.info(created.id)?.status == nil)
        let empty = await fixture.run(["status", "--json"], env: env)
        #expect(empty.stdout == "null\n")
        #expect(empty.stderr.isEmpty)
        let bare = await fixture.run(["status"], env: env)
        #expect(bare.exitCode == .ok)
        #expect(bare.stdout.isEmpty)
        #expect(bare.stderr == "belfry: no status set for terminal \(created.id); `belfry diagnostics` shows the server\n")

        let control = await fixture.run(["attention", "--level", "none"],
                                        env: ["BELFRY_TERMINAL_ID": created.id, "BELFRY_CONTROL_SECRET": created.secrets.control.value])
        #expect(control.exitCode == .ok)
    }

    @Test(arguments: CLITransport.allCases) func labelsNeedTheControlSecret(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create(labels: ["phase": "build"])
        let statusOnly = await fixture.run(["label", created.id, "phase=review"], env: ["BELFRY_STATUS_SECRET": created.secrets.status.value])
        #expect(statusOnly.exitCode == .failed)
        #expect(statusOnly.stderr == "belfry: not permitted: this needs the process's control secret\n")

        let env = ["BELFRY_TERMINAL_ID": created.id, "BELFRY_CONTROL_SECRET": created.secrets.control.value]
        let updated = await fixture.run(["label", "phase=review", "owner=kolo"], env: env)
        #expect(updated.stdout == "owner=kolo\nphase=review\n")
        let removed = await fixture.run(["label", created.id, "--remove", "owner", "--json"], env: env)
        #expect(removed.stdout == #"{"labels":{"phase":"review"}}"# + "\n")
        #expect(await fixture.run(["label"], env: env).exitCode == .usage)
        #expect(await fixture.run(["label", "Bad=1"], env: env).exitCode == .usage)
    }

    @Test(arguments: CLITransport.allCases) func signalCloseAndForget(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create(policy: .creatorOnly)
        #expect(await fixture.run(["signal", created.id, "BOGUS"]).exitCode == .usage)
        #expect(await fixture.run(["signal", created.id, "USR1"], env: ["BELFRY_CLIENT": "kolo"]).exitCode == .failed)
        let env = ["BELFRY_CLIENT": "kolo", "BELFRY_CONTROL_SECRET": created.secrets.control.value]
        #expect(await fixture.run(["signal", created.id, "SIGUSR1", "--json"], env: env).stdout
            == #"{"id":"\#(created.id)","signal":\#(SIGUSR1)}"# + "\n")
        // This platform's number: 30 on macOS, 10 on Linux.
        #expect(await fixture.provider.signals.map(\.signal) == [SIGUSR1])

        let forgetRunning = await fixture.run(["forget", created.id])
        #expect(forgetRunning.exitCode == .failed)
        #expect(forgetRunning.stderr == "belfry: terminal \(created.id) is running\n")
        // Ending a process is not gated by creatorOnly.
        #expect(await fixture.run(["close", created.id], env: ["BELFRY_CLIENT": "batty"]).exitCode == .ok)
        #expect(await fixture.info(created.id)?.state == .exited(code: 0))
        #expect(await fixture.run(["forget", created.id, "--json"]).stdout == #"{"id":"\#(created.id)"}"# + "\n")
        #expect(await fixture.run(["info", created.id]).exitCode == .notFound)
        #expect(await fixture.run(["close", created.id]).exitCode == .notFound)

        let plain = try await fixture.create()
        #expect(await fixture.run(["signal", "TERM"], env: ["BELFRY_TERMINAL_ID": plain.id]).exitCode == .ok)
        #expect(await fixture.info(plain.id)?.state == .exited(code: 0))
    }
}

@Suite(.timeLimit(.minutes(1))) struct CLIWaitTests {
    @Test(arguments: CLITransport.allCases) func waitExitReturnsAtOnceForAnExitedProcess(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        try await fixture.provider.terminate(created.id, by: .local("kolo"))
        let result = await fixture.run(["wait", created.id, "--exit", "--json"])
        #expect(result.stdout == #"{"code":0,"event":"exit","id":"\#(created.id)"}"# + "\n")
    }

    @Test(arguments: CLITransport.allCases) func waitExitBlocksUntilTheProcessEnds(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        async let waited = fixture.run(["wait", created.id, "--exit"])
        var attached = fixture.attached.makeAsyncIterator()
        #expect(await attached.next() == created.id)
        #expect(await fixture.run(["close", created.id]).exitCode == .ok)
        let result = await waited
        #expect(result.exitCode == .ok)
        #expect(result.stdout == "exited 0\n")
    }

    @Test(arguments: CLITransport.allCases) func waitMatchSeesOnlyNewOutput(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        #expect(await fixture.run(["send", created.id, "old PASS"]).exitCode == .ok)
        var attached = fixture.attached.makeAsyncIterator()
        #expect(await attached.next() == created.id)
        async let waited = fixture.run(["wait", created.id, "--match", "PASS|FAIL"])
        #expect(await attached.next() == created.id)
        #expect(await fixture.run(["send", created.id, "running"]).exitCode == .ok)
        #expect(await fixture.run(["send", created.id, "\u{1B}[31mFA"]).exitCode == .ok)
        #expect(await fixture.run(["send", created.id, "IL\u{1B}[0m"]).exitCode == .ok)
        let result = await waited
        #expect(result.stdout == "matched FAIL\n")
        #expect(await fixture.run(["wait", created.id, "--match", "("]).exitCode == .usage)
    }

    @Test(arguments: CLITransport.allCases) func waitAttentionReturnsWhenAsked(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        async let waited = fixture.run(["wait", created.id, "--attention", "--json"])
        var attached = fixture.attached.makeAsyncIterator()
        #expect(await attached.next() == created.id)
        let env = ["BELFRY_STATUS_SECRET": created.secrets.status.value]
        #expect(await fixture.run(["attention", created.id, "--level", "review", "--reason", "done"], env: env).exitCode == .ok)
        let result = await waited
        #expect(result.stdout == #"{"attention":{"level":"review","reason":"done"},"event":"attention","id":"\#(created.id)"}"# + "\n")
        #expect(await fixture.run(["wait", created.id, "--attention"]).stdout == "attention review: done\n")
    }

    @Test(arguments: CLITransport.allCases) func waitTimesOutWithExitFour(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        let result = await fixture.run(["wait", created.id, "--exit", "--timeout", "2"], sleep: { duration in
            if duration != .seconds(2) { try await never(duration) }
        })
        #expect(result.exitCode == .timedOut)
        #expect(result.stderr == "belfry: timed out after 2s\n")
    }

    @Test(arguments: CLITransport.allCases) func waitQuietReturnsAfterSilence(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        let result = await fixture.run(["wait", created.id, "--quiet", "1.5"], sleep: { duration in
            if duration != .milliseconds(1500) { try await never(duration) }
        })
        #expect(result.exitCode == .ok)
        #expect(result.stdout == "quiet\n")
    }

    @Test(arguments: CLITransport.allCases) func waitNeedsExactlyOneCondition(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create()
        #expect(await fixture.run(["wait", created.id]).exitCode == .usage)
        #expect(await fixture.run(["wait", created.id, "--exit", "--attention"]).exitCode == .usage)
        #expect(await fixture.run(["wait", created.id, "--quiet", "0"]).exitCode == .usage)
        #expect(await fixture.run(["wait", "nope", "--exit"]).exitCode == .notFound)
    }
}

/// Issue 0209: one wait on several terminals.
@Suite(.timeLimit(.minutes(1))) struct CLIWaitSeveralTests {
    func ask(_ fixture: CLIFixture, _ created: CreatedTerminal) async -> ExitCode {
        let env = ["BELFRY_STATUS_SECRET": created.secrets.status.value]
        return await fixture.run(["attention", created.id, "--level", "review", "--reason", "done"], env: env).exitCode
    }

    @Test(arguments: CLITransport.allCases) func theFirstToMeetItWinsAndIsNamed(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let (a, b, c) = (try await fixture.create(), try await fixture.create(), try await fixture.create())
        async let waited = fixture.run(["wait", a.id, b.id, c.id, "--attention", "--json"])
        var attached = fixture.attached.makeAsyncIterator()
        var seen: Set<String> = []
        for _ in 0..<3 { seen.insert(try #require(await attached.next())) }
        #expect(seen == [a.id, b.id, c.id])
        #expect(await ask(fixture, b) == .ok)
        let result = await waited
        #expect(result.exitCode == .ok)
        #expect(result.stdout == #"{"attention":{"level":"review","reason":"done"},"event":"attention","id":"\#(b.id)"}"# + "\n")
        let text = await fixture.run(["wait", a.id, b.id, "--attention"])
        #expect(text.stdout == "\(b.id) attention review: done\n")
    }

    @Test(arguments: CLITransport.allCases) func allWaitsForEveryOne(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let (a, b) = (try await fixture.create(), try await fixture.create())
        async let waited = fixture.run(["wait", a.id, b.id, "--exit", "--all"])
        var attached = fixture.attached.makeAsyncIterator()
        for _ in 0..<2 { _ = await attached.next() }
        #expect(await fixture.run(["close", b.id]).exitCode == .ok)
        #expect(await fixture.run(["close", a.id]).exitCode == .ok)
        let result = await waited
        #expect(result.exitCode == .ok)
        #expect(result.stdout == "\(a.id) exited 0\n\(b.id) exited 0\n")
        let json = await fixture.run(["wait", a.id, b.id, "--exit", "--all", "--json"])
        #expect(json.stdout == #"[{"code":0,"event":"exit","id":"\#(a.id)"},{"code":0,"event":"exit","id":"\#(b.id)"}]"# + "\n")
        let one = await fixture.run(["wait", a.id, "--exit", "--all", "--json"])
        #expect(one.stdout == #"[{"code":0,"event":"exit","id":"\#(a.id)"}]"# + "\n")
    }

    @Test(arguments: CLITransport.allCases) func aFilterPicksTheMatchingProcessesAtTheStart(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let a = try await fixture.create(tags: ["claude"])
        let b = try await fixture.create(tags: ["claude"])
        let other = try await fixture.create()
        async let waited = fixture.run(["wait", "--tag", "claude", "--attention"])
        var attached = fixture.attached.makeAsyncIterator()
        var seen: Set<String> = []
        for _ in 0..<2 { seen.insert(try #require(await attached.next())) }
        #expect(seen == [a.id, b.id])
        #expect(await ask(fixture, other) == .ok)
        #expect(await ask(fixture, b) == .ok)
        let result = await waited
        #expect(result.stdout == "\(b.id) attention review: done\n")

        let build = try await fixture.create(labels: ["role": "build"])
        try await fixture.provider.terminate(build.id, by: .local("kolo"))
        #expect(await fixture.run(["wait", "--label", "role=build", "--exit"]).stdout == "\(build.id) exited 0\n")
        let none = await fixture.run(["wait", "--label", "role=build", "--attention"])
        #expect(none.exitCode == .notFound)
        #expect(none.stderr == "belfry: no running terminal matches --label role=build\n")
        #expect(await fixture.run(["wait", a.id, "--tag", "claude", "--exit"]).exitCode == .usage)
    }

    @Test(arguments: CLITransport.allCases) func anUnknownOrEndedTerminalEndsItNamingIt(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let (a, b) = (try await fixture.create(), try await fixture.create())
        async let waited = fixture.run(["wait", a.id, b.id, "--attention"])
        var attached = fixture.attached.makeAsyncIterator()
        for _ in 0..<2 { _ = await attached.next() }
        #expect(await fixture.run(["close", a.id]).exitCode == .ok)
        let ended = await waited
        #expect(ended.exitCode == .failed)
        #expect(ended.stderr == "belfry: \(a.id): the process exited\n")

        let unknown = await fixture.run(["wait", b.id, "nope", "--exit"])
        #expect(unknown.exitCode == .notFound)
        #expect(unknown.stderr == "belfry: no terminal nope\n")
        #expect(await fixture.run(["forget", a.id]).exitCode == .ok)
        let forgotten = await fixture.run(["wait", a.id, b.id, "--attention"])
        #expect(forgotten.exitCode == .notFound)
        #expect(forgotten.stderr == "belfry: no terminal \(a.id)\n")
    }

    @Test(arguments: CLITransport.allCases) func severalTimeOutWithExitFour(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let (a, b) = (try await fixture.create(), try await fixture.create())
        let result = await fixture.run(["wait", a.id, b.id, "--exit", "--timeout", "2"], sleep: { duration in
            if duration != .seconds(2) { try await never(duration) }
        })
        #expect(result.exitCode == .timedOut)
        #expect(result.stderr == "belfry: timed out after 2s\n")
    }

    @Test func theNumberOfIdsIsBounded() async throws {
        let fixture = try await CLIFixture.make(.inProcess)
        let ids = (0...64).map { "t\($0)" }
        let result = await fixture.run(["wait"] + ids + ["--exit"])
        #expect(result.exitCode == .usage)
        #expect(result.stderr == "belfry: wait takes at most 64 ids\n")
    }
}
