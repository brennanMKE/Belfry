// DescriptionTests.swift

#if os(macOS)
import BelfryClient
import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

@Suite struct TerminalDescriptionModelTests {
    @Test func descriptionsAreOneLineOfOneTo256BytesWithoutControlCharacters() {
        #expect(TerminalDescription.problem(with: "Fix the flaky login test") == nil)
        #expect(TerminalDescription.problem(with: "Überprüfung 🔔 der Glocke") == nil)
        #expect(TerminalDescription.problem(with: String(repeating: "a", count: 256)) == nil)
        #expect(TerminalDescription.problem(with: String(repeating: "é", count: 128)) == nil)
        #expect(TerminalDescription.problem(with: "") == "a description is 1 to 256 bytes of UTF-8")
        #expect(TerminalDescription.problem(with: String(repeating: "a", count: 257)) == "a description is 1 to 256 bytes of UTF-8")
        #expect(TerminalDescription.problem(with: String(repeating: "é", count: 129)) != nil)
        for bad in ["two\nlines", "carriage\rreturn", "a\ttab", "bell\u{07}", "del\u{7F}", "c1\u{85}", "line\u{2028}sep", "para\u{2029}sep"] {
            #expect(TerminalDescription.problem(with: bad) == "a description is one line without control characters")
        }
        #expect(!TerminalDescription.isValid("x\ny") && TerminalDescription.isValid("x y"))
    }

    @Test func createRequestsCarryADescriptionAndOlderOnesDecode() throws {
        let request = CreateTerminalRequest(description: "Build the docs")
        let data = try BelfryJSON.encoder().encode(request)
        #expect(try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: data) == request)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["description"] as? String == "Build the docs")
        #expect(try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(#"{"columns":80}"#.utf8)).description == nil)

        let local = LocalCreateRequest(arguments: ["claude"], terminalDescription: "Review PR 12")
        let localData = try BelfryJSON.encoder().encode(local)
        #expect(try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: localData) == local)
        var localObject = try #require(try JSONSerialization.jsonObject(with: localData) as? [String: Any])
        #expect(localObject["description"] as? String == "Review PR 12")
        localObject["description"] = nil
        let older = try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: JSONSerialization.data(withJSONObject: localObject))
        #expect(older.terminalDescription == nil)
        #expect(LocalCreateRequest(arguments: ["claude"], terminalDescription: "a\nb").problem
                == "a description is one line without control characters")
        #expect(!local.description.contains("Review"))
    }

    @Test func terminalInfoAndRecordsCarryTheDescriptionAndOlderJSONDecodesToNil() throws {
        let info = TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24,
                                description: "Deploy")
        let data = try BelfryJSON.encoder().encode(info)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)
        #expect((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["description"] as? String == "Deploy")
        let old = #"{"id":"t1","title":"sh","createdAt":"2027-01-15T08:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8))
        #expect(decoded.description == nil)
        let none = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(decoded)) as? [String: Any])
        #expect(none["description"] == nil)

        #expect(TerminalRecord(info).description == "Deploy")
        let record = TerminalRecord(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), description: "x")
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(record)) == record)
        let oldRecord = #"{"id":"t1","createdAt":"2027-01-15T08:00:00Z","state":"exited"}"#
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: Data(oldRecord.utf8)).description == nil)
    }

    @Test func metadataFramesTellSetFromClearedFromUnchanged() throws {
        let set = StreamFrame.metadata(.descriptionChanged(to: "Deploy"))
        let cleared = StreamFrame.metadata(.descriptionChanged(to: nil))
        #expect(try StreamFrame(decoding: set.encoded()) == set)
        #expect(try StreamFrame(decoding: cleared.encoded()) == cleared)
        #expect(String(decoding: try BelfryJSON.encoder().encode(TerminalMetadata.descriptionChanged(to: "Deploy")), as: UTF8.self)
                == #"{"description":"Deploy"}"#)
        #expect(String(decoding: try BelfryJSON.encoder().encode(TerminalMetadata.descriptionChanged(to: nil)), as: UTF8.self)
                == #"{"descriptionCleared":true}"#)
        let decode = { (json: String) in try BelfryJSON.decoder().decode(TerminalMetadata.self, from: Data(json.utf8)) }
        #expect(try decode(#"{"description":"Deploy"}"#).descriptionChange == .set("Deploy"))
        #expect(try decode(#"{"descriptionCleared":true}"#).descriptionChange == .cleared)
        #expect(try decode(#"{"title":"vim"}"#).descriptionChange == nil)
        #expect(try decode(#"{"descriptionCleared":false}"#).descriptionChange == nil)
    }

    @Test func patchBodiesNeedTheKeyAndAnswersWriteNull() throws {
        let decoder = BelfryJSON.decoder()
        #expect(try decoder.decode(TerminalDescriptionRequest.self, from: Data(#"{"description":"x"}"#.utf8)).description == "x")
        #expect(try decoder.decode(TerminalDescriptionRequest.self, from: Data(#"{"description":null}"#.utf8)).description == nil)
        #expect(throws: DecodingError.self) { try decoder.decode(TerminalDescriptionRequest.self, from: Data("{}".utf8)) }
        #expect(String(decoding: try BelfryJSON.encoder().encode(TerminalDescriptionRequest(description: nil)), as: UTF8.self)
                == #"{"description":null}"#)
        #expect(String(decoding: try BelfryJSON.encoder().encode(TerminalDescriptionResponse(description: nil)), as: UTF8.self)
                == #"{"description":null}"#)
        #expect(try decoder.decode(TerminalDescriptionResponse.self, from: Data(#"{"description":"y"}"#.utf8)).description == "y")
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalDescriptionServerTests {
    @Test func devicesDescribeAtCreateAndChangeItOverTLS() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let other = try DeviceIdentity.ephemeral(name: "other")
        try await LoopbackServer.with(pairedClients: [book, other]) { server in
            let client = server.client(book)
            #expect(try await client.info().offers(ServerCapability.terminalDescription))

            let created = try await client.create(CreateTerminalRequest(description: "Run the nightly build"))
            #expect(created.description == "Run the nightly build")
            #expect(try await client.terminals().first?.description == "Run the nightly build")
            await #expect(throws: BelfryClientError.http(status: 400, message: "a description is one line without control characters", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.create(CreateTerminalRequest(description: "two\nlines"))
            }
            await #expect(throws: BelfryClientError.http(status: 400, message: "a description is 1 to 256 bytes of UTF-8", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.create(CreateTerminalRequest(description: ""))
            }

            let observer = FrameReader(client.stream(created.id, role: .observer))
            #expect(try await observer.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()

            #expect(try await client.updateDescription(created.id, to: "Nightly build, take two") == "Nightly build, take two")
            #expect(try await observer.next() == .metadata(TerminalMetadata(description: "Nightly build, take two")))
            #expect(try await client.updateDescription(created.id, to: nil) == nil)
            #expect(try await observer.next() == .metadata(TerminalMetadata(descriptionCleared: true)))
            #expect(try await client.terminals().first?.description == nil)
            await #expect(throws: BelfryClientError.http(status: 400, message: "a description is one line without control characters", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.updateDescription(created.id, to: "bad\u{1B}[31m")
            }

            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: only the device that created this terminal may do that", code: BelfryErrorCode.notPermitted)) {
                _ = try await server.client(other).updateDescription(created.id, to: "mine")
            }
            await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal nope", code: BelfryErrorCode.notFound)) {
                _ = try await client.updateDescription("nope", to: "x")
            }
            try await client.terminate(created.id)
            await #expect(throws: BelfryClientError.http(status: 409, message: "terminal \(created.id) has exited", code: BelfryErrorCode.conflict)) {
                _ = try await client.updateDescription(created.id, to: "too late")
            }
        }
    }

    @Test func theLocalTierDescribesLikeItTagsAndOnlyRunningProcesses() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider)
        let kolo = ClientIdentity.local("kolo")
        let created = try await tier.create(LocalCreateRequest(arguments: ["claude"], terminalDescription: "Agent: triage"), for: kolo)
        #expect(created.description == "Agent: triage")
        let shell = try await tier.create(CreateTerminalRequest(description: "Shell"), for: kolo)
        #expect(shell.description == "Shell")
        await #expect(throws: PTYProviderError.invalidRequest("a description is one line without control characters")) {
            _ = try await tier.create(CreateTerminalRequest(description: "a\nb"), for: kolo)
        }
        await #expect(throws: PTYProviderError.invalidRequest("a description is 1 to 256 bytes of UTF-8")) {
            _ = try await tier.create(LocalCreateRequest(arguments: ["claude"], terminalDescription: ""), for: kolo)
        }

        #expect(try await tier.updateDescription(created.id, to: "Agent: fix", by: .local("batty"), secret: nil) == "Agent: fix")
        #expect(try await tier.terminal(created.id).description == "Agent: fix")

        let guarded = try await tier.create(LocalCreateRequest(arguments: ["claude"], controllerPolicy: .creatorOnly), for: kolo)
        await #expect(throws: PTYProviderError.notPermitted("only the creator of this process may control it")) {
            try await tier.updateDescription(guarded.id, to: "x", by: .local("batty"), secret: guarded.secrets.control.value)
        }
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's control secret")) {
            try await tier.updateDescription(guarded.id, to: "x", by: kolo, secret: guarded.secrets.status.value)
        }
        #expect(try await tier.updateDescription(guarded.id, to: "x", by: kolo, secret: guarded.secrets.control.value) == "x")

        try await tier.terminate(created.id, by: kolo)
        await #expect(throws: PTYProviderError.conflict("terminal \(created.id) has exited")) {
            try await tier.updateDescription(created.id, to: nil, by: kolo, secret: nil)
        }
    }

    @Test func theLocalSocketServesTheDescriptionRoute() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "agora")
        let created = try await client.create(LocalCreateRequest(arguments: ["claude"], terminalDescription: "Before"))
        #expect(created.description == "Before")
        #expect(try await client.updateDescription(created.id, to: "After", secret: nil) == "After")
        let cleared = try await rawRequest(server.path, .patch, BelfryLocalPaths.description(created.id),
                                           body: Data(#"{"description":null}"#.utf8))
        #expect(cleared.code == 200 && String(decoding: cleared.body, as: UTF8.self) == #"{"description":null}"#)
        #expect(try await client.terminals(labels: [:]).first?.description == nil)
        let empty = try await rawRequest(server.path, .patch, BelfryLocalPaths.description(created.id), body: Data("{}".utf8))
        #expect(empty.code == 400)
        let bad = try await rawRequest(server.path, .patch, BelfryLocalPaths.description(created.id),
                                       body: Data(#"{"description":"a\nb"}"#.utf8))
        #expect(bad.code == 400)
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalDescriptionShellTests {
    func makeProvider(records: TerminalRecordStore? = nil) -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                           records: records))
    }

    @Test func shellTerminalsKeepTheDescriptionInRecordsThroughExit() async throws {
        let store = TerminalRecordStore()
        let provider = makeProvider(records: store)
        let device = ClientIdentity(deviceName: "air", keyHash: "ab")
        let created = try await provider.create(CreateTerminalRequest(command: "cat", description: "Tail the log"), for: device)
        #expect(created.description == "Tail the log" && store.record(created.id)?.description == "Tail the log")

        let observer = try await provider.attach(created.id, role: .observer, for: device)
        let access = ProcessAccess(provider: provider)
        try await access.updateDescription(created.id, to: "Tail the other log", by: device, secret: nil)
        #expect(store.record(created.id)?.description == "Tail the other log")
        try await access.updateDescription(created.id, to: nil, by: device, secret: nil)
        #expect(store.record(created.id)?.description == nil)
        try await access.updateDescription(created.id, to: "Final", by: device, secret: nil)
        var changes: [TerminalMetadata.DescriptionChange] = []
        try await provider.terminate(created.id, by: device)
        for await frame in observer.frames {
            if case .metadata(let metadata) = frame, let change = metadata.descriptionChange { changes.append(change) }
            if case .exited = frame { break }
        }
        #expect(changes == [.set("Tail the other log"), .cleared, .set("Final")])
        _ = await provider.terminals()
        let ended = try #require(store.record(created.id))
        #expect(ended.state == .exited && ended.description == "Final")
        let status = await TerminalStatusLookup.statuses([created.id], in: provider) { _ in true }
        #expect(status.first?.record?.description == "Final")

        let local = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"], terminalDescription: "Local"),
                                                   for: .local("batty"))
        #expect(local.description == "Local" && store.record(local.id)?.description == "Local")
        let localObserver = try await provider.attach(local.id, role: .observer, for: .local("batty"))
        try await provider.terminate(local.id, by: .local("batty"))
        for await frame in localObserver.frames { if case .exited = frame { break } }
    }

    @Test func theDescriptionSurvivesAHandoff() async throws {
        let provider = makeProvider()
        let client = ClientIdentity.local("batty")
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"], terminalDescription: "Kept"), for: client)
        let state = await provider.prepareHandoff()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try encoder.encode(state))
        #expect(decoded.terminals.first?.info.description == "Kept")
        // Adopt into a second provider without the PTY, so the first keeps (and ends) the shell.
        var copy = decoded
        copy.terminals = copy.terminals.map { terminal in
            var terminal = terminal
            terminal.masterFD = nil
            terminal.info.state = .exited(code: 0)
            return terminal
        }
        let restored = makeProvider()
        _ = await restored.adopt(copy)
        #expect(await restored.terminals().first?.description == "Kept")
        await provider.cancelHandoff()
        let attachment = try await provider.attach(created.terminal.id, role: .observer, for: client)
        try await provider.terminate(created.terminal.id, by: client)
        for await frame in attachment.frames { if case .exited = frame { break } }
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalDescriptionCLITests {
    @Test(arguments: CLITransport.allCases) func listInfoCreateAndDescribe(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = await fixture.run(["create", "--description", "Review the release", "--json", "--", "claude"],
                                        env: ["BELFRY_CLIENT": "agora"])
        #expect(created.exitCode == .ok)
        let terminal = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(created.stdout.utf8))
        #expect(terminal.description == "Review the release")
        #expect(await fixture.run(["create", "--description", "", "--", "claude"]).exitCode == .usage)

        let all = await fixture.run(["list"])
        #expect(all.stdout.contains("\tDESCRIPTION\t") && all.stdout.contains("\tclaude\tReview the release\t"))
        let info = await fixture.run(["info", terminal.id])
        #expect(info.stdout.contains("description: Review the release\n"))

        #expect(await fixture.run(["describe", terminal.id]).stdout == "Review the release\n")
        let set = await fixture.run(["describe", terminal.id, "--set", "Ship it"])
        #expect(set.exitCode == .ok && set.stdout == "Ship it\n")
        let shown = await fixture.run(["describe", "--json"], env: ["BELFRY_TERMINAL_ID": terminal.id])
        #expect(shown.stdout == #"{"description":"Ship it"}"# + "\n")
        let cleared = await fixture.run(["describe", terminal.id, "--clear", "--json"])
        #expect(cleared.stdout == #"{"description":null}"# + "\n")
        #expect(await fixture.run(["describe", terminal.id]).stdout == "")
        #expect(await fixture.run(["info", terminal.id]).stdout.contains("description: -\n"))
        #expect(await fixture.run(["describe", terminal.id, "--set", "a\tb"]).exitCode == .usage)
        #expect(await fixture.run(["describe", terminal.id, "--set", "a", "--clear"]).exitCode == .usage)

        let guarded = try await fixture.create(client: "kolo", policy: .creatorOnly)
        let refused = await fixture.run(["describe", guarded.id, "--set", "x"], env: ["BELFRY_CLIENT": "kolo"])
        #expect(refused.exitCode == .failed)
        let allowed = await fixture.run(["describe", guarded.id, "--set", "x"],
                                        env: ["BELFRY_CLIENT": "kolo", "BELFRY_CONTROL_SECRET": guarded.secrets.control.value])
        #expect(allowed.stdout == "x\n")
    }
}
#endif
