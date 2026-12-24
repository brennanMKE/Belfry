// CreateAsParentTests.swift

#if os(macOS)
import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Darwin
import Foundation
import Testing

/// Issue 0208: `belfry create --as-parent` makes a terminal belong to the device that created
/// the caller's own terminal.
@Suite(.timeLimit(.minutes(1))) struct CreateAsParentTierTests {
    static let bookHash = String(repeating: "a", count: 64)
    static let padHash = String(repeating: "b", count: 64)
    let book = ClientIdentity(deviceName: "book", keyHash: Self.bookHash)
    let now = UInt64(Date().timeIntervalSince1970 * 1_000_000)

    /// 100 is the parent's shell, 200 a process started from it, 300 a process outside it.
    var facts: [Int32: ProcessFacts] {
        [100: ProcessFacts(pid: 100, parent: 1, startTime: now - 1_000_000, session: 100, name: "zsh"),
         200: ProcessFacts(pid: 200, parent: 100, startTime: now - 500_000, session: 200, name: "belfry"),
         300: ProcessFacts(pid: 300, parent: 1, startTime: now - 500_000, session: 300, name: "orphan")]
    }

    func fixture(limits: TerminalLimits = TerminalLimits()) -> (EchoProvider, LocalTier) {
        let provider = EchoProvider()
        let table = facts
        return (provider, LocalTier(provider: provider, limiter: TerminalLimiter(limits: limits), processFacts: { table[$0] }))
    }

    /// A parent terminal Batty on the device `book` opened, with a Project label, its shell pid 100.
    func parent(_ provider: EchoProvider, creator: ClientIdentity? = nil) async throws -> CreatedTerminal {
        let created = try await provider.create(CreateTerminalRequest(command: "zsh", labels: ["batty.project": "dumont"],
                                                                      exportSecrets: [.status, .control], client: "batty"),
                                                for: creator ?? book)
        await provider.setPID(created.id, 100)
        return created
    }

    func asParent(_ labels: [String: String] = [:]) -> LocalCreateRequest {
        LocalCreateRequest(arguments: ["claude"], displayName: "claude", labels: labels, asParent: true)
    }

    func clientRefusal(_ name: String) -> PTYProviderError {
        .invalidRequest("an as-parent terminal names its real caller as its client, not \(name); set BELFRY_CLIENT to this program's own name")
    }

    @Test func takesTheParentsDeviceTheCallersNameAndNoneOfItsLabels() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        let created = try await tier.create(asParent(["role": "agent"]), for: .local("dumont"), secret: parent.secrets.status.value,
                                            caller: ClientRequestCaller(pid: 200))
        #expect(created.terminal.creator == .device(name: "book", keyHash: Self.bookHash))
        #expect(created.terminal.client == "dumont")
        #expect(created.terminal.labels == ["role": "agent"])
        #expect(created.terminal.parent == parent.id)
        #expect(created.terminal.purpose == .agent)
        let listed = try #require(await tier.terminals().first { $0.id == created.id })
        #expect(listed.parent == parent.id && listed.client == "dumont" && listed.labels["batty.project"] == nil)
        #expect(await tier.terminals().first { $0.id == parent.id }?.parent == nil)

        let control = try await tier.create(asParent(), for: .local("kolo"), secret: parent.secrets.control.value,
                                            caller: ClientRequestCaller(pid: 100))
        #expect(control.terminal.creator?.keyHash == Self.bookHash && control.terminal.client == "kolo")
    }

    /// Batty's constraint: a terminal with its Mac's key and client `batty` is one Batty opened,
    /// so the new terminal's client is the real caller's, never `batty` or the parent's own.
    @Test func neverTakesBattyOrTheParentsOwnClientName() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        await #expect(throws: clientRefusal("batty")) {
            _ = try await tier.create(asParent(), for: .local("batty"), secret: parent.secrets.status.value,
                                      caller: ClientRequestCaller(pid: 200))
        }
        let kolo = try await provider.create(CreateTerminalRequest(command: "zsh", client: "kolo"),
                                             for: ClientIdentity(deviceName: "pad", keyHash: Self.padHash))
        await provider.setPID(parent.id, 1)
        await provider.setPID(kolo.id, 100)
        await #expect(throws: clientRefusal("kolo")) {
            _ = try await tier.create(asParent(), for: .local("kolo"), secret: kolo.secrets.status.value, caller: ClientRequestCaller(pid: 200))
        }
        #expect(await provider.terminals().count == 2)
    }

    /// Issue 0223: an agent the CLI started (client `belfry`) can start another with the CLI's
    /// default name; any other name still may not repeat the parent's, and `batty` never.
    @Test func theCLIsOwnNameMayNestInItselfButNoOtherClientsMay() async throws {
        let (provider, tier) = fixture()
        let agent = try await provider.create(CreateTerminalRequest(command: "zsh", exportSecrets: [.status], client: "belfry"),
                                              for: book)
        await provider.setPID(agent.id, 100)
        let nested = try await tier.create(asParent(), for: .local("belfry"), secret: agent.secrets.status.value,
                                           caller: ClientRequestCaller(pid: 200))
        #expect(nested.terminal.creator == book.creator && nested.terminal.client == "belfry" && nested.terminal.parent == agent.id)
        await #expect(throws: clientRefusal("batty")) {
            _ = try await tier.create(asParent(), for: .local("batty"), secret: agent.secrets.status.value,
                                      caller: ClientRequestCaller(pid: 200))
        }

        let dumont = try await provider.create(CreateTerminalRequest(command: "zsh", exportSecrets: [.status], client: "dumont"),
                                               for: book)
        await provider.setPID(agent.id, 1)
        await provider.setPID(dumont.id, 100)
        await #expect(throws: clientRefusal("dumont")) {
            _ = try await tier.create(asParent(), for: .local("dumont"), secret: dumont.secrets.status.value,
                                      caller: ClientRequestCaller(pid: 200))
        }
        let fromDumont = try await tier.create(asParent(), for: .local("belfry"), secret: dumont.secrets.status.value,
                                               caller: ClientRequestCaller(pid: 200))
        #expect(fromDumont.terminal.client == "belfry" && fromDumont.terminal.parent == dumont.id)
        #expect(await provider.terminals().count == 4)
    }

    @Test func needsTheParentsSecretAndNeverSaysWhichWasWrong() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        let refusal = PTYProviderError.notPermitted("an as-parent create needs its terminal's status or control secret")
        for secret in [nil, "nope", parent.secrets.status.value + "x"] {
            await #expect(throws: refusal) {
                _ = try await tier.create(asParent(), for: .local("dumont"), secret: secret, caller: ClientRequestCaller(pid: 200))
            }
        }
        #expect(await provider.terminals().map(\.id) == [parent.id])
    }

    @Test func needsACallerThatIsPartOfTheParent() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        let secret = parent.secrets.status.value
        let refusal = ClientRequestCallerRefusal(terminal: parent.id)
        for caller in [ClientRequestCaller(pid: 300), ClientRequestCaller(pid: nil), ClientRequestCaller(pid: 200, startTime: 7)] {
            await #expect(throws: refusal) { _ = try await tier.create(asParent(), for: .local("dumont"), secret: secret, caller: caller) }
        }
        await #expect(throws: refusal) { _ = try await tier.create(asParent(), for: .local("dumont"), secret: secret) }
        #expect(await provider.terminals().map(\.id) == [parent.id])
    }

    /// A parent no device created fails clearly: never a terminal that quietly becomes local.
    @Test func refusesAParentNoDeviceCreated() async throws {
        let (provider, tier) = fixture()
        for creator in [ClientIdentity.local("batty"), ClientIdentity(deviceName: "server user")] {
            let parent = try await parent(provider, creator: creator)
            await #expect(throws: PTYProviderError.conflict("terminal \(parent.id) wasn't created by a paired device, so there is no device to create as")) {
                _ = try await tier.create(asParent(), for: .local("dumont"), secret: parent.secrets.status.value,
                                          caller: ClientRequestCaller(pid: 200))
            }
            try await provider.terminate(parent.id, by: creator)
        }
        #expect(await provider.terminals().count == 2)
        #expect(await provider.terminals().allSatisfy { $0.state != .running })
    }

    @Test func refusesAParentThatHasExited() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        try await provider.terminate(parent.id, by: book)
        await #expect(throws: PTYProviderError.conflict("terminal \(parent.id) has exited")) {
            _ = try await tier.create(asParent(), for: .local("dumont"), secret: parent.secrets.status.value, caller: ClientRequestCaller(pid: 200))
        }
    }

    /// The parent's device is the one that created it, not the one controlling it now.
    @Test func theDeviceIsTheParentsCreatorNotItsController() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        await provider.update(parent.id) { info in
            info.controller = "pad"
            info.controlledBy = .device(name: "pad", keyHash: Self.padHash)
        }
        let created = try await tier.create(asParent(), for: .local("dumont"), secret: parent.secrets.status.value,
                                            caller: ClientRequestCaller(pid: 200))
        #expect(created.terminal.creator == .device(name: "book", keyHash: Self.bookHash))
    }

    /// Only the server sets `parent`, and only for an `asParent` create.
    @Test func anOrdinaryCreateHasNoParent() async throws {
        let (_, tier) = fixture()
        var request = LocalCreateRequest(arguments: ["claude"])
        request.parent = "t9"
        let created = try await tier.create(request, for: .local("dumont"))
        #expect(created.terminal.parent == nil && created.terminal.creator == .local(client: "dumont"))
    }

    @Test func theDeviceControlsItWithControlOwnAlone() async throws {
        let (provider, tier) = fixture()
        let parent = try await parent(provider)
        let created = try await tier.create(asParent(), for: .local("dumont"), secret: parent.secrets.status.value,
                                            caller: ClientRequestCaller(pid: 200))
        let child = try #require(await tier.terminals().first { $0.id == created.id })
        let bookDevice = Caller(device: PairedDevice(pin: KeyPin(hex: Self.bookHash), name: "book", pairedAt: Date(), permissions: [.controlOwn]))
        #expect(bookDevice.owns(child))
        #expect(bookDevice.canSee(child))
        for action in [Caller.Action.observe, .control, .terminate, .forget] {
            #expect(throws: Never.self) { try bookDevice.check(action, on: child) }
        }
        let padDevice = Caller(device: PairedDevice(pin: KeyPin(hex: Self.padHash), name: "pad", pairedAt: Date(),
                                                    permissions: [.controlOwn, .observeLocal]))
        #expect(!padDevice.canSee(child))
        #expect(book.isCreator(of: child))
        #expect(!ClientIdentity.local("dumont").isCreator(of: child))
    }

    @Test func countsTowardTheDevicesLimitsNotTheLocalClients() async throws {
        let (provider, tier) = fixture(limits: TerminalLimits(activePerCreator: 2, agentPerCreator: 2))
        let parent = try await parent(provider)
        #expect(await tier.usage(for: book).active == 1)
        let created = try await tier.create(asParent(), for: .local("dumont"), secret: parent.secrets.status.value,
                                            caller: ClientRequestCaller(pid: 200))
        #expect(created.usage?.active == 2)
        #expect(await tier.usage(for: book).active == 2)
        #expect(await tier.usage(for: book).agentActive == 1)
        #expect(await tier.usage(for: .local("dumont")).active == 0)
        do {
            _ = try await tier.create(asParent(), for: .local("dumont"), secret: parent.secrets.status.value, caller: ClientRequestCaller(pid: 200))
            Issue.record("a third terminal for book was allowed")
        } catch let refusal as BelfryLimitRefusal {
            guard case .terminalLimit(let limit, let active, _, _) = refusal else { Issue.record("\(refusal)"); return }
            #expect(limit == 2 && active == 2)
        }
        let own = try await tier.create(LocalCreateRequest(arguments: ["sh"]), for: .local("dumont"))
        #expect(own.terminal.creator == .local(client: "dumont"))
        #expect(await tier.usage(for: .local("dumont")).active == 1)
        #expect(TerminalLimiter.key(ClientIdentity(deviceName: "book", keyHash: Self.bookHash, localClient: "dumont")) == "device:\(Self.bookHash)")
    }
}

@Suite struct CreateAsParentWireTests {
    @Test func asParentIsOmittedUnlessSetAndParentIsNeverOnTheWire() throws {
        var request = LocalCreateRequest(arguments: ["claude"])
        request.parent = "t1"
        let plain = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(request)) as? [String: Any])
        #expect(plain["asParent"] == nil && plain["parent"] == nil)
        request.asParent = true
        let encoded = try BelfryJSON.encoder().encode(request)
        let json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["asParent"] as? Bool == true && json["parent"] == nil)
        let decoded = try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: encoded)
        #expect(decoded.asParent == true && decoded.parent == nil)

        var object = json
        object["parent"] = "t7"
        let smuggled = try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(smuggled.parent == nil)
        #expect(ServerCapability.localCreateAsParent == "local.createAsParent")
    }

    @Test func terminalInfoAndRecordsCarryTheParentAndOlderJSONDecodesToNil() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let info = TerminalInfo(id: "t2", title: "claude", createdAt: when, columns: 80, rows: 24, parent: "t1")
        let data = try BelfryJSON.encoder().encode(info)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)
        #expect((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["parent"] as? String == "t1")
        let old = #"{"id":"t1","title":"sh","createdAt":"2027-01-15T08:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8))
        #expect(decoded.parent == nil)
        #expect((try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(decoded)) as? [String: Any])?["parent"] == nil)

        let record = TerminalRecord(info)
        #expect(record.parent == "t1")
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(record)) == record)
        let oldRecord = #"{"id":"t1","createdAt":"2027-01-15T08:00:00Z","state":"exited"}"#
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: Data(oldRecord.utf8)).parent == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct CreateAsParentShellTests {
    let book = ClientIdentity(deviceName: "book", keyHash: String(repeating: "a", count: 64))

    func makeProvider(records: TerminalRecordStore) -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                           records: records))
    }

    func info(_ provider: ShellProvider, _ id: String) async -> TerminalInfo? {
        await provider.terminals().first { $0.id == id }
    }

    /// `parent` is in the list, in records, kept after the parent ends, and carried across a
    /// hand-off.
    @Test func theParentIsListedRecordedKeptAndCarriedAcrossAHandoff() async throws {
        let store = TerminalRecordStore()
        let provider = makeProvider(records: store)
        let parent = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"], exportSecrets: [.status]), for: book)
        let shell = try #require(parent.terminal.pid)
        let start = UInt64(parent.terminal.createdAt.timeIntervalSince1970 * 1_000_000)
        let table: [Int32: ProcessFacts] = [
            shell: ProcessFacts(pid: shell, parent: 1, startTime: start, session: shell, name: "cat"),
            200: ProcessFacts(pid: 200, parent: shell, startTime: start + 1, session: 200, name: "belfry"),
        ]
        let tier = LocalTier(provider: provider, processFacts: { table[$0] })
        let created = try await tier.create(LocalCreateRequest(arguments: ["/bin/cat"], asParent: true), for: .local("dumont"),
                                            secret: parent.secrets.status.value, caller: ClientRequestCaller(pid: 200))
        let id = created.terminal.id
        #expect(created.terminal.parent == parent.id)
        #expect(await tier.terminals().first { $0.id == id }?.parent == parent.id)
        #expect(await info(provider, id)?.creator == book.creator)
        #expect(await info(provider, id)?.client == "dumont")
        #expect(store.record(id)?.parent == parent.id)

        let watcher = try await provider.attach(parent.id, role: .observer, for: book)
        try await provider.terminate(parent.id, by: book)
        for await frame in watcher.frames { if case .exited = frame { break } }
        #expect(await info(provider, id)?.parent == parent.id)
        let status = await TerminalStatusLookup.statuses([id], in: provider) { _ in true }
        #expect(status.first?.record?.parent == parent.id && status.first?.terminal?.parent == parent.id)

        let state = await provider.prepareHandoff()
        #expect(state.terminals.first { $0.info.id == id }?.info.parent == parent.id)
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try PropertyListEncoder().encode(state))
        #expect(decoded.terminals.first { $0.info.id == id }?.info.parent == parent.id)
        await provider.cancelHandoff()

        let observer = try await provider.attach(id, role: .observer, for: book)
        try await provider.terminate(id, by: book)
        for await frame in observer.frames { if case .exited = frame { break } }
        #expect(store.record(id)?.parent == parent.id)
    }
}

@Suite(.timeLimit(.minutes(1))) struct CreateAsParentVerbTests {
    let book = ClientIdentity(deviceName: "book", keyHash: String(repeating: "a", count: 64))

    /// A parent `creator` made, with this process as its shell, and the environment its shell has.
    func fixture(_ transport: CLITransport, creator: ClientIdentity? = nil) async throws -> (CLIFixture, CreatedTerminal, [String: String]) {
        let fixture = try await CLIFixture.make(transport)
        let parent = try await fixture.provider.create(CreateTerminalRequest(command: "zsh", labels: ["batty.project": "dumont"],
                                                                             exportSecrets: [.status, .control], client: "batty"),
                                                       for: creator ?? book)
        await fixture.provider.setPID(parent.id, getpid())
        return (fixture, parent, ["BELFRY_TERMINAL_ID": parent.id, "BELFRY_STATUS_SECRET": parent.secrets.status.value,
                                  "BELFRY_CLIENT": "dumont"])
    }

    @Test(arguments: CLITransport.allCases) func createsAsTheParentsDevice(_ transport: CLITransport) async throws {
        let (fixture, parent, env) = try await fixture(transport)
        let output = await fixture.run(["create", "--as-parent", "--json", "--label", "role=agent", "--", "claude"], env: env)
        #expect(output.exitCode == .ok, "\(output.stderr)")
        let created = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(output.stdout.utf8))
        #expect(created.creator == book.creator)
        #expect(created.client == "dumont")
        #expect(created.labels == ["role": "agent"])
        #expect(created.parent == parent.id)
        let info = await fixture.run(["info", created.id], env: env)
        #expect(info.stdout.contains("parent: \(parent.id)\n"))
        let children = await fixture.run(["list", "--parent", parent.id, "--json"], env: env)
        let listed = try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(children.stdout.utf8))
        #expect(listed.map(\.id) == [created.id])
        let none = await fixture.run(["list", "--parent", created.id, "--json"], env: env)
        #expect(none.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "[]")

        var control = env
        control["BELFRY_STATUS_SECRET"] = nil
        control["BELFRY_CONTROL_SECRET"] = parent.secrets.control.value
        let withControl = await fixture.run(["create", "--as-parent", "--", "claude"], env: control)
        #expect(withControl.exitCode == .ok, "\(withControl.stderr)")
    }

    /// Issue 0223: an agent `belfry create --as-parent` started without BELFRY_CLIENT starts
    /// another the same way.
    @Test(arguments: CLITransport.allCases) func anAgentTheCLIStartedStartsAnotherWithoutANameOfItsOwn(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let agent = try await fixture.provider.create(CreateTerminalRequest(command: "claude", exportSecrets: [.status], client: "belfry"),
                                                      for: book)
        await fixture.provider.setPID(agent.id, getpid())
        let env = ["BELFRY_TERMINAL_ID": agent.id, "BELFRY_STATUS_SECRET": agent.secrets.status.value]
        let output = await fixture.run(["create", "--as-parent", "--json", "--", "claude"], env: env)
        #expect(output.exitCode == .ok, "\(output.stderr)")
        let created = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(output.stdout.utf8))
        #expect(created.creator == book.creator && created.client == "belfry" && created.parent == agent.id)
    }

    @Test(arguments: CLITransport.allCases) func needsTheTerminalAndItsSecret(_ transport: CLITransport) async throws {
        let (fixture, _, env) = try await fixture(transport)
        var noID = env
        noID["BELFRY_TERMINAL_ID"] = nil
        let outside = await fixture.run(["create", "--as-parent", "--", "claude"], env: noID)
        #expect(outside.exitCode == .usage)
        #expect(outside.stderr.contains("--as-parent acts for the terminal it runs in: BELFRY_TERMINAL_ID isn't set"))
        var noSecret = env
        noSecret["BELFRY_STATUS_SECRET"] = nil
        let secretless = await fixture.run(["create", "--as-parent", "--", "claude"], env: noSecret)
        #expect(secretless.exitCode == .usage)
        var wrongSecret = env
        wrongSecret["BELFRY_STATUS_SECRET"] = "nope"
        let wrong = await fixture.run(["create", "--as-parent", "--", "claude"], env: wrongSecret)
        #expect(wrong.exitCode == .failed)
        #expect(await fixture.provider.terminals().count == 1)
    }

    @Test(arguments: CLITransport.allCases) func aLocalParentFailsClearly(_ transport: CLITransport) async throws {
        let (fixture, parent, env) = try await fixture(transport, creator: .local("batty"))
        let output = await fixture.run(["create", "--as-parent", "--", "claude"], env: env)
        #expect(output.exitCode == .failed)
        #expect(output.stderr.contains("terminal \(parent.id) wasn't created by a paired device"))
        #expect(await fixture.provider.terminals().count == 1)
    }

    @Test(arguments: CLITransport.allCases) func refusesTheClientNameBatty(_ transport: CLITransport) async throws {
        let (fixture, _, env) = try await fixture(transport)
        var batty = env
        batty["BELFRY_CLIENT"] = "batty"
        let output = await fixture.run(["create", "--as-parent", "--", "claude"], env: batty)
        #expect(output.exitCode == .failed)
        #expect(output.stderr.contains("not batty"))
        #expect(await fixture.provider.terminals().count == 1)
    }

    /// An older host ignores `asParent`, so the CLI checks for the capability before sending
    /// anything: it fails, and no terminal is made.
    @Test func aHostWithoutTheCapabilityIsRefusedBeforeAnythingIsCreated() async throws {
        let (fixture, _, env) = try await fixture(.inProcess)
        let output = await fixture.run(["create", "--as-parent", "--", "claude"], env: env,
                                       wrap: { HookedLocalTierClient(base: $0, beforeStart: { $0 }) })
        #expect(output.exitCode == .failed)
        #expect(output.stderr == "belfry: this host's Belfry can't create terminals as the parent's device (it lacks local.createAsParent); update it\n")
        #expect(await fixture.provider.terminals().count == 1)

        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: ForgetfulProvider(base: provider))
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "dumont")
        await #expect(throws: LocalTierError.unsupported(ServerCapability.localCreateAsParent)) {
            _ = try await client.createAsParent(LocalCreateRequest(arguments: ["claude"]), secret: "s")
        }
        #expect(await provider.terminals().isEmpty)
        try await server.stop()
    }
}
#endif
