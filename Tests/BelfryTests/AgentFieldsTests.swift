// AgentFieldsTests.swift

#if os(macOS)
import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct AgentFrameTests {
    @Test(arguments: [
        StreamFrame.sequencedInput(seq: 0x0102_0304_0506_0708, Data("ls\n".utf8)),
        .sequencedInput(seq: 0, Data()),
        .inputAck(seq: UInt64.max),
        .closeInput,
        .status(TerminalStatusReport(attention: TerminalAttention(level: .approval, reason: "run tests?"),
                                     status: TerminalStatus(schema: "agora.agent/1", body: #"{"state":"waiting"}"#))),
        .status(TerminalStatusReport()),
        .metadata(TerminalMetadata(labels: ["agora.task": "123"])),
    ])
    func roundTrips(_ frame: StreamFrame) throws {
        #expect(try StreamFrame(decoding: frame.encoded()) == frame)
    }

    @Test func newKindsFollowTheExistingOnes() {
        #expect(StreamFrame.sequencedInput(seq: 1, Data()).encoded().first == 11)
        #expect(StreamFrame.inputAck(seq: 1).encoded() == Data([12, 0, 0, 0, 0, 0, 0, 0, 1]))
        #expect(StreamFrame.closeInput.encoded() == Data([13]))
        #expect(StreamFrame.status(TerminalStatusReport()).encoded().first == 14)
        #expect(StreamFrame.metadata(TerminalMetadata()).encoded().first == 10)
    }

    @Test func rejectsMalformedNewKinds() {
        #expect(throws: StreamFrame.DecodeError.malformed(11)) { try StreamFrame(decoding: Data([11, 0, 1])) }
        #expect(throws: StreamFrame.DecodeError.malformed(12)) { try StreamFrame(decoding: Data([12, 0])) }
        #expect(throws: StreamFrame.DecodeError.malformed(13)) { try StreamFrame(decoding: Data([13, 0])) }
        #expect(throws: StreamFrame.DecodeError.malformed(14)) { try StreamFrame(decoding: Data([14]) + Data("nope".utf8)) }
        #expect(throws: StreamFrame.DecodeError.malformed(15)) { try StreamFrame(decoding: Data([15])) }
        #expect(throws: StreamFrame.DecodeError.malformed(16)) { try StreamFrame(decoding: Data([16])) }
        #expect(throws: StreamFrame.DecodeError.malformed(17)) { try StreamFrame(decoding: Data([17])) }
        #expect(throws: StreamFrame.DecodeError.malformed(18)) { try StreamFrame(decoding: Data([18])) }
        #expect(throws: StreamFrame.DecodeError.malformed(19)) { try StreamFrame(decoding: Data([19])) }
        #expect(throws: StreamFrame.DecodeError.malformed(20)) { try StreamFrame(decoding: Data([20])) }
        #expect(throws: StreamFrame.DecodeError.unknownType(21)) { try StreamFrame(decoding: Data([21])) }
    }

    @Test func gateTreatsSequencedInputAndCloseInputAsControllerFrames() {
        for frame in [StreamFrame.sequencedInput(seq: 1, Data("x".utf8)), .closeInput] {
            #expect(StreamGate.check(frame, role: .controller) == .forward)
            guard case .refuse = StreamGate.check(frame, role: .observer) else {
                Issue.record("observer frame \(frame) was forwarded")
                continue
            }
        }
        for frame in [StreamFrame.inputAck(seq: 1), .status(TerminalStatusReport())] {
            #expect(StreamGate.isLiveServerFrame(frame))
            guard case .refuse = StreamGate.check(frame, role: .controller) else {
                Issue.record("client sent \(frame) and it was forwarded")
                continue
            }
        }
        #expect(!StreamGate.isLiveServerFrame(.sequencedInput(seq: 1, Data())))
        #expect(!StreamGate.isLiveServerFrame(.closeInput))
    }
}

@Suite struct AgentModelTests {
    func json(_ value: some Encodable) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(value)) as! [String: Any]
    }

    @Test func deviceCreatorIsAlsoWrittenAsTheLegacyOwner() throws {
        let info = TerminalInfo(id: "t", title: "t", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                                creator: .device(name: "air", keyHash: "ab"), labels: ["runtime": "claude"])
        let object = try json(info)
        #expect(object["creator"] as? [String: String] == ["type": "device", "deviceName": "air", "keyHash": "ab"])
        #expect(object["owner"] as? [String: String] == ["deviceName": "air", "keyHash": "ab"])
        #expect(object["kind"] as? String == "terminal")
        #expect(object["controllerPolicy"] as? String == "any")
        #expect(object["attention"] as? [String: String] == ["level": "none"])
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: BelfryJSON.encoder().encode(info)) == info)

        let local = TerminalInfo(id: "k", title: "k", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24,
                                 creator: .local(client: "kolo"), kind: .pipe, controllerPolicy: .creatorOnly)
        let localObject = try json(local)
        #expect(localObject["creator"] as? [String: String] == ["type": "local", "client": "kolo"])
        #expect(localObject["owner"] == nil)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: BelfryJSON.encoder().encode(local)) == local)
    }

    @Test func decodesTerminalInfoFromBeforeCreator() throws {
        let legacy = #"""
        {"id":"t1","title":"zsh","createdAt":"1970-01-01T00:00:00Z","columns":80,"rows":24,"pixelWidth":0,"pixelHeight":0,
         "observerCount":0,"state":{"running":{}},"owner":{"deviceName":"air","keyHash":"ab"}}
        """#
        let info = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(legacy.utf8))
        #expect(info.creator == .device(name: "air", keyHash: "ab"))
        #expect(info.labels.isEmpty && info.kind == .terminal && info.controllerPolicy == .any)
        #expect(info.attention == .none && info.status == nil)

        let request = try BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(#"{"columns":90,"rows":30}"#.utf8))
        #expect(request == CreateTerminalRequest(columns: 90, rows: 30))
        #expect(request.exportSecrets == [.status])
    }

    @Test func createdTerminalIsATerminalInfoPlusSecrets() throws {
        let info = TerminalInfo(id: "t", title: "t", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
        let created = CreatedTerminal(terminal: info, secrets: .generate())
        let data = try BelfryJSON.encoder().encode(created)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)
        #expect(try BelfryJSON.decoder().decode(CreatedTerminal.self, from: data) == created)
        #expect(created.id == "t")
        let secrets = try #require(try json(created)["secrets"] as? [String: String])
        #expect(secrets == ["control": created.secrets.control.value, "status": created.secrets.status.value])
        #expect(try !String(decoding: BelfryJSON.encoder().encode(info), as: UTF8.self).contains("secret"))
    }

    @Test func secretsAreRandomRedactedAndScoped() {
        let secrets = ProcessSecrets.generate()
        #expect(secrets.control != secrets.status)
        #expect(secrets.control.value.count == 43)
        #expect(ProcessSecret.generate() != ProcessSecret.generate())
        #expect("\(secrets)".contains(secrets.control.value) == false)
        #expect(String(reflecting: secrets.status).contains(secrets.status.value) == false)
        #expect(secrets.scope(of: secrets.control.value) == .control)
        #expect(secrets.scope(of: secrets.status.value) == .status)
        #expect(secrets.scope(of: secrets.status.value + "x") == nil)
        #expect(secrets.scope(of: "") == nil)
        #expect(SecretScope.control.satisfies(.status) && SecretScope.control.satisfies(.control))
        #expect(SecretScope.status.satisfies(.status) && !SecretScope.status.satisfies(.control))
    }

    @Test func labelRules() {
        #expect(TerminalLabels.problem(with: ["agora.task": "123", "runtime": "claude", "a-b_c": ""]) == nil)
        #expect(TerminalLabels.problem(with: ["Agora": "x"]) != nil)
        #expect(TerminalLabels.problem(with: ["": "x"]) != nil)
        #expect(TerminalLabels.problem(with: [String(repeating: "k", count: 65): "x"]) != nil)
        #expect(TerminalLabels.problem(with: ["k": String(repeating: "v", count: 257)]) != nil)
        #expect(TerminalLabels.problem(with: Dictionary(uniqueKeysWithValues: (0..<33).map { ("k\($0)", "") })) != nil)
        #expect(TerminalLabels.parse("agora.task=a=b")! == ("agora.task", "a=b"))
        #expect(TerminalLabels.parse("novalue") == nil)
        #expect(TerminalLabels.matches(["a": "1", "b": "2"], ["a": "1"]))
        #expect(!TerminalLabels.matches(["a": "1"], ["a": "1", "b": "2"]))
        #expect(BelfryServer.labelFilter("label=a=1&label=b%3D2&terminal=x") == ["a": "1", "b": "2"])
        #expect(BelfryServer.labelFilter("label=BAD=1") == nil)
    }

    @Test func attentionAndStatusLimits() {
        #expect(TerminalAttention(level: .question, reason: "which branch?").problem == nil)
        #expect(TerminalAttention(level: .question, reason: "two\nlines").problem != nil)
        #expect(TerminalAttention(level: .review, reason: String(repeating: "r", count: 257)).problem != nil)
        #expect(TerminalStatus(schema: "", body: "").problem != nil)
        #expect(TerminalStatus(schema: "s", body: String(repeating: "b", count: 16 * 1024 + 1)).problem != nil)
        #expect(TerminalStatus(schema: "agora.agent/1", body: "{}").problem == nil)
    }

    @Test func creatorMatching() {
        let device = TerminalInfo(id: "d", title: "", createdAt: Date(), columns: 1, rows: 1, creator: .device(name: "air", keyHash: "ab"))
        let local = TerminalInfo(id: "l", title: "", createdAt: Date(), columns: 1, rows: 1, creator: .local(client: "kolo"))
        let unknown = TerminalInfo(id: "u", title: "", createdAt: Date(), columns: 1, rows: 1)
        #expect(ClientIdentity(deviceName: "renamed", keyHash: "ab").isCreator(of: device))
        #expect(!ClientIdentity(deviceName: "air", keyHash: "cd").isCreator(of: device))
        #expect(ClientIdentity.local("kolo").isCreator(of: local))
        #expect(!ClientIdentity.local("batty").isCreator(of: local))
        #expect(!ClientIdentity(deviceName: "kolo", keyHash: "ab", localClient: "kolo").isCreator(of: local))
        #expect(!ClientIdentity.local("kolo").isCreator(of: unknown))
        #expect(ClientIdentity.local("kolo").creator == .local(client: "kolo"))
        #expect(ClientIdentity(deviceName: "server user").creator == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ProcessAccessTests {
    let provider = EchoProvider()
    var access: ProcessAccess { ProcessAccess(provider: provider) }

    @Test func attentionAndStatusNeedThatProcesssSecret() async throws {
        let kolo = ClientIdentity.local("kolo")
        let created = try await provider.create(CreateTerminalRequest(), for: kolo)
        let other = try await provider.create(CreateTerminalRequest(), for: kolo)
        let watcher = try await provider.attach(created.id, role: .observer, for: .local("batty"))
        var frames = watcher.frames.makeAsyncIterator()

        let ask = TerminalAttention(level: .approval, reason: "push?")
        let refused = PTYProviderError.notPermitted("this needs the process's status secret")
        await #expect(throws: refused) { try await access.setAttention(created.id, ask, secret: nil) }
        await #expect(throws: refused) { try await access.setAttention(created.id, ask, secret: other.secrets.status.value) }
        await #expect(throws: PTYProviderError.notFound("missing")) {
            try await access.setAttention("missing", ask, secret: created.secrets.status.value)
        }

        try await access.setAttention(created.id, ask, secret: created.secrets.status.value)
        #expect(await frames.next() == .status(TerminalStatusReport(attention: ask)))
        let status = TerminalStatus(schema: "agora.agent/1", body: #"{"state":"waiting"}"#)
        try await access.setStatus(created.id, status, secret: created.secrets.control.value)
        #expect(await frames.next() == .status(TerminalStatusReport(attention: ask, status: status)))
        #expect(await provider.info(created.id)?.attention == ask)
        #expect(await provider.info(created.id)?.status == status)
        #expect(await provider.info(other.id)?.attention == TerminalAttention.none)

        await #expect(throws: PTYProviderError.invalidRequest("attention reason must be one line")) {
            try await access.setAttention(created.id, TerminalAttention(level: .question, reason: "a\nb"), secret: created.secrets.status.value)
        }

        // A new attachment hears the current state right after the grid.
        let late = try await provider.attach(created.id, role: .observer, for: .local("batty"))
        #expect(late.statusReport == TerminalStatusReport(attention: ask, status: status))
        #expect(BelfryServer.openingFrames(for: late).last == .status(TerminalStatusReport(attention: ask, status: status)))
        try await access.setStatus(created.id, nil, secret: created.secrets.status.value)
        try await access.setAttention(created.id, .none, secret: created.secrets.status.value)
        let quiet = try await provider.attach(created.id, role: .observer, for: .local("batty"))
        #expect(quiet.statusReport == nil)
        #expect(BelfryServer.openingFrames(for: quiet).last == .geometry(quiet.grid))
    }

    @Test func labelsNeedTheControlSecret() async throws {
        let created = try await provider.create(CreateTerminalRequest(labels: ["agora.task": "1", "runtime": "claude"]),
                                                for: .local("kolo"))
        let watcher = try await provider.attach(created.id, role: .observer, for: .local("batty"))
        var frames = watcher.frames.makeAsyncIterator()
        await #expect(throws: PTYProviderError.notPermitted("this needs the process's control secret")) {
            try await access.updateLabels(created.id, set: ["agora.task": "2"], secret: created.secrets.status.value)
        }
        let labels = try await access.updateLabels(created.id, set: ["agora.task": "2"], remove: ["runtime"],
                                                   secret: created.secrets.control.value)
        #expect(labels == ["agora.task": "2"])
        #expect(await frames.next() == .metadata(TerminalMetadata(labels: ["agora.task": "2"])))
        #expect(await provider.info(created.id)?.labels == ["agora.task": "2"])
        await #expect(throws: PTYProviderError.self) {
            try await access.updateLabels(created.id, set: ["Bad": "x"], secret: created.secrets.control.value)
        }
    }

    @Test func creatorOnlyControlNeedsTheCreatorAndForLocalCreatorsTheControlSecret() async throws {
        let kolo = ClientIdentity.local("kolo")
        let pipe = try await provider.create(CreateTerminalRequest(controllerPolicy: .creatorOnly), for: kolo)
        let notCreator = PTYProviderError.notPermitted("only the creator of this process may control it")
        let noSecret = PTYProviderError.notPermitted("this needs the process's control secret")
        await #expect(throws: notCreator) {
            try await access.checkControl(pipe.id, by: .local("batty"), secret: pipe.secrets.control.value)
        }
        await #expect(throws: noSecret) { try await access.checkControl(pipe.id, by: kolo, secret: nil) }
        await #expect(throws: noSecret) { try await access.checkControl(pipe.id, by: kolo, secret: pipe.secrets.status.value) }
        try await access.checkControl(pipe.id, by: kolo, secret: pipe.secrets.control.value)

        let device = ClientIdentity(deviceName: "air", keyHash: "ab")
        let remote = try await provider.create(CreateTerminalRequest(controllerPolicy: .creatorOnly), for: device)
        try await access.checkControl(remote.id, by: device, secret: nil)
        await #expect(throws: notCreator) {
            try await access.checkControl(remote.id, by: ClientIdentity(deviceName: "air", keyHash: "cd"), secret: nil)
        }

        let open = try await provider.create(CreateTerminalRequest(), for: kolo)
        try await access.checkControl(open.id, by: .local("batty"), secret: nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct AgentEndToEndTests {
    @Test func labelsSecretsAcksAndStatusOverTLS() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let client = server.client(book)
            let tagged = try await client.create(CreateTerminalRequest(labels: ["agora.task": "7", "runtime": "claude"],
                                                                       controllerPolicy: .creatorOnly))
            let plain = try await client.create(CreateTerminalRequest())
            #expect(tagged.labels == ["agora.task": "7", "runtime": "claude"])
            #expect(tagged.controllerPolicy == .creatorOnly)
            #expect(await server.provider.secrets(for: tagged.id) == tagged.secrets)
            #expect(try await client.terminals().map(\.id).sorted() == [plain.id, tagged.id].sorted())
            #expect(try await client.terminals(labels: ["agora.task": "7"]).map(\.id) == [tagged.id])
            #expect(try await client.terminals(labels: ["agora.task": "7", "runtime": "codex"]).isEmpty)

            await #expect(throws: BelfryClientError.http(status: 400, message: "label key \"Bad\" must be 1 to 64 bytes of [a-z0-9._-]", code: BelfryErrorCode.invalidRequest)) {
                _ = try await client.create(CreateTerminalRequest(labels: ["Bad": "x"]))
            }
            await #expect(throws: BelfryClientError.http(status: 409, message: "no pipes here", code: BelfryErrorCode.conflict)) {
                _ = try await client.create(CreateTerminalRequest(kind: .pipe))
            }

            // The device creator controls its creatorOnly terminal by its key alone.
            let stream = client.stream(tagged.id, role: .controller)
            let frames = FrameReader(stream)
            #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await frames.next() == .replayEnd)
            _ = try await frames.next()
            try await stream.ping()
            try await stream.send(.sequencedInput(seq: 41, Data("hi".utf8)))
            #expect(try await frames.next() == .output(Data("hi".utf8)))
            #expect(try await frames.next() == .inputAck(seq: 41))

            try await ProcessAccess(provider: server.provider)
                .setAttention(tagged.id, TerminalAttention(level: .question, reason: "which?"), secret: tagged.secrets.status.value)
            #expect(try await frames.next() == .status(TerminalStatusReport(attention: TerminalAttention(level: .question, reason: "which?"))))
            #expect(try await client.terminals(labels: ["agora.task": "7"]).first?.attention.level == .question)

            let observer = FrameReader(client.stream(tagged.id, role: .observer))
            #expect(try await observer.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await observer.next() == .replay(Data("hi".utf8)))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()
            #expect(try await observer.next() == .status(TerminalStatusReport(attention: TerminalAttention(level: .question, reason: "which?"))))
        }
    }
}
#endif
