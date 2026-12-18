// UnknownValueTests.swift

#if os(macOS)
@testable import BelfryClient
@testable import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct UnknownValueTests {
    func json(_ value: some Encodable) throws -> String {
        String(decoding: try BelfryJSON.encoder().encode(value), as: UTF8.self)
    }

    func roundTrip<T: BelfryOpenEnum>(_ type: T.Type, known: [T]) throws {
        let decoded = try BelfryJSON.decoder().decode(T.self, from: Data(#""from-a-newer-peer""#.utf8))
        #expect(decoded == .unknown("from-a-newer-peer"))
        #expect(!decoded.isKnown)
        #expect(try json(decoded) == #""from-a-newer-peer""#)
        #expect(T(rawValue: "from-a-newer-peer") == nil)
        #expect(T.allCases == known)
        for value in known {
            #expect(try BelfryJSON.decoder().decode(T.self, from: Data(try json(value).utf8)) == value)
            #expect(try json(value) == "\"\(value.rawValue)\"")
            #expect(T(rawValue: value.rawValue) == value)
        }
    }

    @Test func eachOpenEnumKeepsAnUnknownValueAndEncodesItBack() throws {
        try roundTrip(TerminalKind.self, known: [.terminal, .pipe])
        try roundTrip(ControllerPolicy.self, known: [.any, .creatorOnly])
        try roundTrip(AttentionLevel.self, known: [.none, .question, .approval, .review])
        try roundTrip(TerminalRole.self, known: [.controller, .observer])
        try roundTrip(LimitScope.self, known: [.device, .agent, .server])
        try roundTrip(SecretScope.self, known: [.control, .status])
        try roundTrip(LocalWebSetupCode.State.self, known: [.available, .used, .locked])
        try roundTrip(TerminalOutputFormat.self, known: [.text, .raw])
    }

    @Test func theWireValuesOfKnownCasesAreUnchanged() {
        #expect(TerminalKind.allCases.map(\.rawValue) == ["terminal", "pipe"])
        #expect(ControllerPolicy.allCases.map(\.rawValue) == ["any", "creatorOnly"])
        #expect(AttentionLevel.allCases.map(\.rawValue) == ["none", "question", "approval", "review"])
        #expect(TerminalRole.allCases.map(\.rawValue) == ["controller", "observer"])
        #expect(LimitScope.allCases.map(\.rawValue) == ["device", "agent", "server"])
        #expect(SecretScope.allCases.map(\.rawValue) == ["control", "status"])
        #expect(LocalWebSetupCode.State.allCases.map(\.rawValue) == ["available", "used", "locked"])
        #expect(TerminalOutputFormat.allCases.map(\.rawValue) == ["text", "raw"])
    }

    @Test func anUnknownCreatorTypeDecodesAndEncodesItsType() throws {
        let creator = try BelfryJSON.decoder().decode(TerminalCreator.self, from: Data(#"{"type":"team","team":"x"}"#.utf8))
        #expect(creator == .unknown(type: "team"))
        #expect(try json(creator) == #"{"type":"team"}"#)
        #expect(creator.keyHash == nil)
        #expect(creator.localClient == nil)
        #expect(!ClientIdentity.local("team").isCreator(of: info(creator: creator)))
    }

    @Test func terminalStateKeepsItsFormAndAcceptsAnUnknownState() throws {
        #expect(try json(TerminalState.running) == #"{"running":{}}"#)
        #expect(try json(TerminalState.exited(code: 3)) == #"{"exited":{"code":3}}"#)
        for state in [TerminalState.running, .exited(code: -1), .unknown("paused")] {
            #expect(try BelfryJSON.decoder().decode(TerminalState.self, from: Data(try json(state).utf8)) == state)
        }
        let paused = try BelfryJSON.decoder().decode(TerminalState.self, from: Data(#"{"paused":{"since":5}}"#.utf8))
        #expect(paused == .unknown("paused"))
        #expect(try json(paused) == #"{"paused":{}}"#)
        #expect(throws: DecodingError.self) { try BelfryJSON.decoder().decode(TerminalState.self, from: Data(#"{"exited":{}}"#.utf8)) }
        #expect(throws: DecodingError.self) { try BelfryJSON.decoder().decode(TerminalState.self, from: Data("{}".utf8)) }
        #expect(BelfryOutputHeaders.state(from: "paused") == .unknown("paused"))
        #expect(BelfryOutputHeaders.state(from: "exited:x") == nil)
        #expect(BelfryOutputHeaders.value(of: .unknown("paused")) == "paused")
    }

    func info(creator: TerminalCreator? = .device(name: "book", keyHash: "ab"), kind: TerminalKind = .terminal,
              policy: ControllerPolicy = .any, state: TerminalState = .running) -> TerminalInfo {
        TerminalInfo(id: "t1", title: "t", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, state: state,
                     creator: creator, kind: kind, controllerPolicy: policy)
    }

    @Test func aTerminalWithEveryNewValueDecodes() throws {
        var source = info(creator: .unknown(type: "team"), kind: .unknown("vm"), policy: .unknown("ownerOnly"),
                          state: .unknown("paused"))
        source.attention = TerminalAttention(level: .unknown("urgent"))
        source.controlledBy = .unknown(type: "team")
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: try BelfryJSON.encoder().encode(source))
        #expect(decoded == source)
    }

    @Test func requestsAServerActsOnStillRefuseUnknownValues() throws {
        let decoder = BelfryJSON.decoder()
        #expect(throws: DecodingError.self) { try decoder.decode(CreateTerminalRequest.self, from: Data(#"{"kind":"vm"}"#.utf8)) }
        #expect(throws: DecodingError.self) {
            try decoder.decode(CreateTerminalRequest.self, from: Data(#"{"controllerPolicy":"ownerOnly"}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            try decoder.decode(CreateTerminalRequest.self, from: Data(#"{"exportSecrets":["status","admin"]}"#.utf8))
        }
        #expect(try decoder.decode(CreateTerminalRequest.self, from: Data(#"{"kind":"pipe"}"#.utf8)).kind == .pipe)
        let local = LocalCreateRequest(arguments: ["/bin/sh"], environment: [:], columns: 80, rows: 24)
        var object = try JSONSerialization.jsonObject(with: try BelfryJSON.encoder().encode(local)) as! [String: Any]
        #expect(try decoder.decode(LocalCreateRequest.self, from: try JSONSerialization.data(withJSONObject: object)).kind == .terminal)
        object["kind"] = "vm"
        #expect(throws: DecodingError.self) {
            try decoder.decode(LocalCreateRequest.self, from: try JSONSerialization.data(withJSONObject: object))
        }
        #expect(TerminalAttention(level: .unknown("urgent")).problem != nil)
        #expect(TerminalAttention(level: .review).problem == nil)
    }

    @Test func unknownValuesGetTheMostRestrictiveTreatment() throws {
        #expect(!SecretScope.unknown("admin").satisfies(.status))
        #expect(!SecretScope.unknown("admin").satisfies(.unknown("admin")))
        #expect(!SecretScope.control.satisfies(.unknown("admin")))
        #expect(SecretScope.control.satisfies(.status))

        #expect(ControllerPolicy.unknown("ownerOnly").restrictsControlToCreator)
        #expect(!ControllerPolicy.any.restrictsControlToCreator)
        #expect(throws: PTYProviderError.self) {
            try ProcessAccess.checkControl(info(policy: .unknown("ownerOnly")), by: .local("other"), secret: nil, secrets: nil)
        }

        let pin = KeyPin(hex: String(repeating: "c", count: 64))
        let localOnly = Caller(device: PairedDevice(pin: pin, name: "book", pairedAt: Date(), permissions: [.observeLocal]))
        let others = Caller(device: PairedDevice(pin: pin, name: "book", pairedAt: Date(), permissions: [.observeOthers]))
        #expect(!localOnly.canSee(creator: .unknown(type: "team")))
        #expect(others.canSee(creator: .unknown(type: "team")))
    }

    @Test func theCLIShowsUnknownValuesOnOneLine() {
        var terminal = info(creator: .unknown(type: "te\nam"), kind: .unknown("v\u{1B}m"), state: .unknown("paused"))
        terminal.attention = TerminalAttention(level: .unknown("urgent"))
        let row = Format.row(terminal, now: Date(timeIntervalSince1970: 0))
        #expect(row[1] == "paused")
        #expect(!row.joined().contains("\n"))
        #expect(!row.joined().contains("\u{1B}"))
        #expect(row[5] == "urgent")
        #expect(Format.idle(terminal, now: Date()) == "-")
        #expect(WebSetupText.statusRow(LocalWebSetupCode(state: .unknown("frozen"), code: nil, passkeys: 0)) != nil)
        #expect(BelfryLimitRefusal.terminalLimit(limit: 1, active: 1, scope: .unknown("gpu"), usage: TerminalUsage(
            active: 1, activeLimit: 1, agentActive: 0, agentLimit: 1, createsRemaining: 0, refillSeconds: 0,
            server: ServerUsage(active: 1, limit: 1))).description.contains("gpu: 1 of 1"))
    }
}

@Suite struct RecordListTests {
    let good = #"{"id":"t1","title":"a","createdAt":"2026-12-17T00:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#

    @Test func aListWithOneUndecodableRecordReturnsTheOthers() throws {
        let bad = #"{"id":"t2","title":"b","createdAt":"2026-12-17T00:00:00Z","columns":"wide","rows":24,"state":{"running":{}}}"#
        let third = good.replacingOccurrences(of: "t1", with: "t3")
        let data = Data("[\(good),\(bad),\"not an object\",\(third)]".utf8)
        let list = try BelfryJSON.decoder().decode(RecordList<TerminalInfo>.self, from: data)
        #expect(list.records.map { $0?.id } == ["t1", nil, nil, "t3"])
    }

    @Test func aRecordWithNewValuesIsKeptNotSkipped() throws {
        let newer = good.replacingOccurrences(of: #""state":{"running":{}}"#,
                                              with: #""state":{"paused":{}},"kind":"vm","creator":{"type":"team"}"#)
        let list = try BelfryJSON.decoder().decode(RecordList<TerminalInfo>.self, from: Data("[\(newer)]".utf8))
        #expect(list.records.first??.state == .unknown("paused"))
        #expect(list.records.first??.kind == .unknown("vm"))
    }

    @Test func theFailureSummaryNamesTheFieldNeverItsContent() throws {
        let bad = good.replacingOccurrences(of: #""rows":24"#, with: #""rows":24,"labels":{"secret-key":5}"#)
        do {
            _ = try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data("[\(bad)]".utf8))
            Issue.record("expected a failure")
        } catch {
            let summary = RecordList<TerminalInfo>.summary(of: error, below: 1)
            #expect(summary == "labels isn't a String")
            #expect(!summary.contains("secret"))
        }
        do {
            _ = try BelfryJSON.decoder().decode([TerminalInfo].self, from: Data(#"[{"id":"t9"}]"#.utf8))
        } catch {
            #expect(RecordList<TerminalInfo>.summary(of: error, below: 1) == "title is missing")
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct UnknownValueWireTests {
    @Test func aNewerServersValuesListAndStatusWithoutHidingTerminals() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let provider = EchoProvider()
        try await LoopbackServer.with(pairedClients: [book], provider: provider) { server in
            let client = server.client(book)
            let first = try await client.create(CreateTerminalRequest()).id
            let second = try await client.create(CreateTerminalRequest()).id
            await provider.update(first) { info in
                info.kind = .unknown("vm")
                info.controllerPolicy = .unknown("ownerOnly")
                info.attention = TerminalAttention(level: .unknown("urgent"))
                info.creator = .unknown(type: "team")
                info.state = .unknown("paused")
            }
            let listed = try await client.terminals()
            #expect(listed.map(\.id) == [first, second])
            #expect(listed.first?.kind == .unknown("vm"))
            #expect(listed.first?.state == .unknown("paused"))
            #expect(listed.first?.creator == .unknown(type: "team"))

            let statuses = try await client.terminalStatuses([first, second])
            #expect(statuses.map(\.id) == [first, second])
            #expect(statuses.first?.state == .unknown)
            #expect(statuses.last?.state == .running)
        }
    }

    @Test func anUnknownRoleMidStreamIsSkippedAndLaterFramesArrive() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let provider = EchoProvider()
        try await LoopbackServer.with(pairedClients: [book], provider: provider) { server in
            let client = server.client(book)
            let id = try await client.create(CreateTerminalRequest()).id
            let stream = client.stream(id, role: .observer)
            let reader = FrameReader(stream)
            while try await reader.next() != .replayEnd {}
            await provider.send(.role(.unknown("overseer")), to: id)
            await provider.send(.metadata(TerminalMetadata(title: "after")), to: id)
            var roles: [StreamFrame] = []
            while true {
                let frame = try await reader.next()
                if frame == .metadata(TerminalMetadata(title: "after")) { break }
                if case .role = frame { roles.append(frame) }
            }
            #expect(roles.isEmpty)
            stream.close()
        }
    }
}
#endif
