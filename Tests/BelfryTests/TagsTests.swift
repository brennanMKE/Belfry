// TagsTests.swift

#if os(macOS)
import BelfryClient
import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

@Suite struct TerminalTagsModelTests {
    @Test func tagsFollowTheLabelKeyRulesAndCountRepeatsOnce() {
        #expect(TerminalTags.problem(with: ["agent.claude", "review", "review", "a-b_c.9"]) == nil)
        #expect(TerminalTags.problem(with: ["Review"]) == "tag \"Review\" must be 1 to 64 bytes of [a-z0-9._-]")
        #expect(TerminalTags.problem(with: [""]) != nil)
        #expect(TerminalTags.problem(with: ["a:b"]) != nil)
        #expect(TerminalTags.problem(with: [String(repeating: "a", count: 65)]) != nil)
        #expect(TerminalTags.problem(with: (0..<32).map { "t\($0)" } + ["t0"]) == nil)
        #expect(TerminalTags.problem(with: (0..<33).map { "t\($0)" }) == "at most 32 tags")
        #expect(TerminalTags.normalized(["b", "a", "b"]) == ["a", "b"])
        #expect(TerminalTags.applying(add: ["c", "a"], remove: ["b", "c"], to: ["a", "b"]) == ["a", "c"])
        #expect(TerminalTags.matches(["a", "b"], ["b"]) && TerminalTags.matches(["a"], []) && !TerminalTags.matches(["a"], ["a", "b"]))
    }

    @Test func createRequestsCarryClientAndTagsAndOlderOnesDecode() throws {
        let request = CreateTerminalRequest(client: "batty", tags: ["review"])
        let decoded = try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: BelfryJSON.encoder().encode(request))
        #expect(decoded == request)
        let old = try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(#"{"columns":80,"rows":24}"#.utf8))
        #expect(old.client == nil && old.tags.isEmpty)
        #expect(request.clientAndTagsProblem == nil)
        #expect(CreateTerminalRequest(client: "Batty App").clientAndTagsProblem
                == "client \"Batty App\" must be 1 to 64 bytes of [a-z0-9._-]")
        #expect(CreateTerminalRequest(tags: ["NO"]).clientAndTagsProblem != nil)

        let local = LocalCreateRequest(arguments: ["claude"], tags: ["agent"])
        #expect(try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: BelfryJSON.encoder().encode(local)) == local)
        var object = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(local)) as? [String: Any])
        object["tags"] = nil
        let olderLocal = try BelfryJSON.decoder().decode(LocalCreateRequest.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(olderLocal.tags.isEmpty && olderLocal.arguments == ["claude"])
        #expect(LocalCreateRequest(arguments: ["claude"], tags: ["Bad"]).problem != nil)
    }

    @Test func terminalInfoRoundTripsAndOlderServersDecodeToNoClientOrTags() throws {
        let info = TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24,
                                creator: .device(name: "air", keyHash: "ab"), client: "agora", tags: ["agent", "review"])
        let data = try BelfryJSON.encoder().encode(info)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["client"] as? String == "agora" && object["tags"] as? [String] == ["agent", "review"])
        // The creator enum is unchanged on the wire.
        #expect((object["creator"] as? [String: String]) == ["type": "device", "deviceName": "air", "keyHash": "ab"])

        let old = #"{"id":"t1","title":"sh","createdAt":"2027-01-15T08:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8))
        #expect(decoded.client == nil && decoded.tags.isEmpty)
        let none = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(decoded)) as? [String: Any])
        #expect(none["client"] == nil && none["tags"] as? [String] == [])
    }

    @Test func recordsMetadataAndTagRequestsCarryTags() throws {
        let record = TerminalRecord(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                    client: "batty", tags: ["x"])
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(record)) == record)
        let old = #"{"id":"t1","createdAt":"2027-01-15T08:00:00Z","state":"exited"}"#
        let oldRecord = try BelfryJSON.decoder().decode(TerminalRecord.self, from: Data(old.utf8))
        #expect(oldRecord.client == nil && oldRecord.tags.isEmpty)
        let info = TerminalInfo(id: "t2", title: "sh", createdAt: Date(), columns: 80, rows: 24, client: "agora", tags: ["a"])
        #expect(TerminalRecord(info).client == "agora" && TerminalRecord(info).tags == ["a"])

        let frame = StreamFrame.metadata(TerminalMetadata(tags: ["a", "b"]))
        #expect(try StreamFrame(decoding: frame.encoded()) == frame)
        #expect(try BelfryJSON.decoder().decode(TerminalMetadata.self, from: Data(#"{"title":"x"}"#.utf8)).tags == nil)

        #expect(try BelfryJSON.decoder().decode(TerminalTagsRequest.self, from: Data(#"{"add":["a"]}"#.utf8))
                == TerminalTagsRequest(add: ["a"]))
        #expect(try BelfryJSON.decoder().decode(TerminalTagsRequest.self, from: Data("{}".utf8)) == TerminalTagsRequest())
    }

    @Test func filtersParseFromQueriesAndAndTogether() throws {
        let filter = try BelfryServer.terminalFilter("label=role%3Dbuild&tag=a&tag=b&client=batty&terminal=x")
        #expect(filter == TerminalFilter(labels: ["role": "build"], tags: ["a", "b"], client: "batty"))
        #expect(throws: TerminalFilter.FilterError.self) { try BelfryServer.terminalFilter("tag=Bad") }
        #expect(throws: TerminalFilter.FilterError.self) { try BelfryServer.terminalFilter("client=a&client=b") }
        #expect(throws: TerminalFilter.FilterError.self) { try BelfryServer.terminalFilter("label=nope") }
        #expect(try BelfryServer.terminalFilter("").isEmpty)

        let info = TerminalInfo(id: "t1", title: "sh", createdAt: Date(), columns: 80, rows: 24, client: "batty",
                                labels: ["role": "build"], tags: ["a", "b", "c"])
        #expect(filter.matches(info))
        #expect(!TerminalFilter(tags: ["d"]).matches(info))
        #expect(!TerminalFilter(client: "agora").matches(info))
        #expect(filter.queryItems.map { "\($0.name)=\($0.value)" } == ["label=role=build", "tag=a", "tag=b", "client=batty"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalTagsServerTests {
    @Test func devicesDeclareTheirAppTagAndFilterOverTLS() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let other = try DeviceIdentity.ephemeral(name: "other")
        try await LoopbackServer.with(pairedClients: [book, other]) { server in
            let client = server.client(book)
            let info = try await client.info()
            #expect(info.offers(ServerCapability.terminalTags) && info.offers(ServerCapability.terminalClient))

            let agent = try await client.create(CreateTerminalRequest(client: "agora", tags: ["review", "agent", "review"]))
            let plain = try await client.create(CreateTerminalRequest(client: "batty"))
            let anonymous = try await client.create(CreateTerminalRequest())
            #expect(agent.client == "agora" && agent.tags == ["agent", "review"])
            #expect(anonymous.client == nil && anonymous.tags.isEmpty)
            #expect(agent.creator == .device(name: "client", keyHash: book.pin.hex))

            #expect(try await client.terminals(tags: ["agent"]).map(\.id) == [agent.id])
            #expect(try await client.terminals(tags: ["agent", "nope"]).isEmpty)
            #expect(try await client.terminals(client: "batty").map(\.id) == [plain.id])
            #expect(try await client.terminals(tags: ["review"], client: "batty").isEmpty)
            #expect(try await client.terminals().count == 3)

            await #expect(throws: BelfryClientError.http(status: 400, message: "client \"Agora App\" must be 1 to 64 bytes of [a-z0-9._-]", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.create(CreateTerminalRequest(client: "Agora App"))
            }
            await #expect(throws: BelfryClientError.http(status: 400, message: "tag \"X\" must be 1 to 64 bytes of [a-z0-9._-]", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.create(CreateTerminalRequest(tags: ["X"]))
            }

            let observer = FrameReader(client.stream(agent.id, role: .observer))
            #expect(try await observer.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()

            #expect(try await client.updateTags(agent.id, add: ["done"], remove: ["review"]) == ["agent", "done"])
            #expect(try await observer.next() == .metadata(TerminalMetadata(tags: ["agent", "done"])))
            #expect(try await client.terminals(tags: ["done"]).map(\.id) == [agent.id])
            await #expect(throws: BelfryClientError.http(status: 400, message: "tag \"Nope\" must be 1 to 64 bytes of [a-z0-9._-]", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.updateTags(agent.id, add: ["Nope"])
            }
            await #expect(throws: BelfryClientError.http(status: 400, message: "at most 32 tags", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.updateTags(agent.id, add: (0..<31).map { "t\($0)" })
            }

            // Another device sees the terminal (observeOthers) but may not change it.
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: only the device that created this terminal may do that", code: BelfryErrorCode.notPermitted)) {
                _ = try await server.client(other).updateTags(agent.id, add: ["mine"])
            }
            await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal nope", code: BelfryErrorCode.notFound)) {
                _ = try await client.updateTags("nope", add: ["a"])
            }
            #expect(try await client.terminals(tags: ["done"]).first?.tags == ["agent", "done"])
        }
    }

    @Test func aDeviceThatMayOnlyObserveCannotTag() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], permissions: [.observeLocal]) { server in
            let local = try await server.provider.create(CreateTerminalRequest(tags: ["a"]), for: .local("batty"))
            #expect(local.client == "batty")
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: terminals opened on this Mac can only be observed", code: BelfryErrorCode.notPermitted)) {
                _ = try await server.client(book).updateTags(local.id, add: ["b"])
            }
            #expect(try await server.client(book).terminals(client: "batty").map(\.tags) == [["a"]])
        }
    }

    @Test func theLocalTierTagsLikeItSignalsAndUsesTheCallersName() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider)
        let kolo = ClientIdentity.local("kolo")
        let created = try await tier.create(LocalCreateRequest(arguments: ["claude"], tags: ["agent"]), for: kolo)
        #expect(created.client == "kolo" && created.tags == ["agent"])
        let shell = try await tier.create(CreateTerminalRequest(client: "other", tags: ["b"]), for: kolo)
        #expect(shell.client == "kolo")

        #expect(try await tier.updateTags(created.id, TerminalTagsRequest(add: ["x"]), by: .local("batty"), secret: nil) == ["agent", "x"])
        #expect(await tier.terminals(TerminalFilter(tags: ["x"], client: "kolo")).map(\.id) == [created.id])
        #expect(await tier.terminals(TerminalFilter(client: "batty")).isEmpty)

        let guarded = try await tier.create(LocalCreateRequest(arguments: ["claude"], controllerPolicy: .creatorOnly), for: kolo)
        await #expect(throws: PTYProviderError.notPermitted("only the creator of this process may control it")) {
            try await tier.updateTags(guarded.id, TerminalTagsRequest(add: ["x"]), by: .local("batty"), secret: guarded.secrets.control.value)
        }
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's control secret")) {
            try await tier.updateTags(guarded.id, TerminalTagsRequest(add: ["x"]), by: kolo, secret: guarded.secrets.status.value)
        }
        #expect(try await tier.updateTags(guarded.id, TerminalTagsRequest(add: ["x"]), by: kolo, secret: guarded.secrets.control.value) == ["x"])
    }

    @Test func theLocalSocketServesTagsAndFilters() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "agora")
        let created = try await client.create(LocalCreateRequest(arguments: ["claude"], tags: ["agent"]))
        _ = try await client.create(LocalCreateRequest(arguments: ["sh"]))
        #expect(try await client.terminals(TerminalFilter(tags: ["agent"], client: "agora")).map(\.id) == [created.id])
        #expect(try await client.updateTags(created.id, TerminalTagsRequest(add: ["b"], remove: ["agent"]), secret: nil) == ["b"])
        #expect(try await client.terminals(TerminalFilter(tags: ["b"])).map(\.id) == [created.id])
        let bad = try await rawRequest(server.path, .get, BelfryPaths.terminals + "?tag=Bad")
        #expect(bad.code == 400)
        let patch = try await rawRequest(server.path, .patch, BelfryLocalPaths.tags(created.id), body: Data(#"{"add":["c"]}"#.utf8))
        #expect(patch.code == 200)
        #expect(try BelfryJSON.decoder().decode(TerminalTagsResponse.self, from: patch.body) == TerminalTagsResponse(tags: ["b", "c"]))
        try await server.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalTagsRecordTests {
    @Test func shellTerminalsKeepTheirClientAndTagsInRecords() async throws {
        let store = TerminalRecordStore()
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                                          environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                          homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                                          records: store))
        let device = ClientIdentity(deviceName: "air", keyHash: "ab")
        let created = try await provider.create(CreateTerminalRequest(command: "cat", client: "agora", tags: ["b", "a"]), for: device)
        #expect(created.client == "agora" && created.tags == ["a", "b"])
        #expect(store.record(created.id)?.client == "agora" && store.record(created.id)?.tags == ["a", "b"])

        let observer = try await provider.attach(created.id, role: .observer, for: device)
        try await ProcessAccess(provider: provider).updateTags(created.id, add: ["c"], remove: ["a"], by: device, secret: nil)
        #expect(store.record(created.id)?.tags == ["b", "c"])
        var sawTags = false
        var exited = false
        try await provider.terminate(created.id, by: device)
        for await frame in observer.frames {
            if frame == .metadata(TerminalMetadata(tags: ["b", "c"])) { sawTags = true }
            if case .exited = frame { exited = true; break }
        }
        #expect(sawTags && exited)
        _ = await provider.terminals()
        let ended = try #require(store.record(created.id))
        #expect(ended.state == .exited && ended.client == "agora" && ended.tags == ["b", "c"])

        let local = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"], tags: ["agent"]), for: .local("batty"))
        #expect(local.client == "batty" && store.record(local.id)?.tags == ["agent"])
        let localObserver = try await provider.attach(local.id, role: .observer, for: .local("batty"))
        try await provider.terminate(local.id, by: .local("batty"))
        for await frame in localObserver.frames { if case .exited = frame { break } }
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalTagsCLITests {
    @Test(arguments: CLITransport.allCases) func listShowsClientAndTagsAndTheTagVerbChangesThem(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = await fixture.run(["create", "--tag", "agent", "--tag", "review", "--json", "--", "claude"],
                                        env: ["BELFRY_CLIENT": "agora"])
        #expect(created.exitCode == .ok)
        let terminal = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(created.stdout.utf8))
        #expect(terminal.client == "agora" && terminal.tags == ["agent", "review"])
        let other = try await fixture.create(client: "batty")

        let all = await fixture.run(["list"])
        #expect(all.stdout.contains("\tagora\t") && all.stdout.contains("\tagent,review\n"))
        let tagged = await fixture.run(["list", "--tag", "agent", "--json"])
        #expect(try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(tagged.stdout.utf8)).map(\.id) == [terminal.id])
        let byClient = await fixture.run(["list", "--client", "batty", "--json"])
        #expect(try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(byClient.stdout.utf8)).map(\.id) == [other.id])
        #expect(await fixture.run(["list", "--tag", "Bad"]).exitCode == .usage)

        let info = await fixture.run(["info", terminal.id])
        #expect(info.stdout.contains("client: agora\n") && info.stdout.contains("tags: agent,review\n"))

        let changed = await fixture.run(["tag", terminal.id, "--add", "done", "--remove", "review"])
        #expect(changed.stdout == "agent\ndone\n")
        let shown = await fixture.run(["tag", "--json"], env: ["BELFRY_TERMINAL_ID": terminal.id])
        #expect(shown.stdout == #"{"tags":["agent","done"]}"# + "\n")
        #expect(await fixture.run(["tag", terminal.id, "--add", "NO"]).exitCode == .usage)
        #expect(await fixture.run(["create", "--tag", "NO", "--", "sh"]).exitCode == .usage)

        let guarded = try await fixture.create(client: "kolo", policy: .creatorOnly)
        let refused = await fixture.run(["tag", guarded.id, "--add", "x"], env: ["BELFRY_CLIENT": "kolo"])
        #expect(refused.exitCode == .failed)
        let allowed = await fixture.run(["tag", guarded.id, "--add", "x"],
                                        env: ["BELFRY_CLIENT": "kolo", "BELFRY_CONTROL_SECRET": guarded.secrets.control.value])
        #expect(allowed.stdout == "x\n")
    }
}
#endif
