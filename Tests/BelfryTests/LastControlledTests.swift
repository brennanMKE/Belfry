// LastControlledTests.swift

#if os(macOS)
import BelfryCLIKit
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

@Suite struct LastControlledModelTests {
    @Test func terminalInfoAndRecordsCarryItAndOlderJSONDecodesToNil() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let info = TerminalInfo(id: "t1", title: "sh", createdAt: when, columns: 80, rows: 24, lastControlledAt: when)
        let data = try BelfryJSON.encoder().encode(info)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)
        #expect((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["lastControlledAt"] as? String == "2027-01-15T08:00:00Z")
        let old = #"{"id":"t1","title":"sh","createdAt":"2027-01-15T08:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8))
        #expect(decoded.lastControlledAt == nil)
        #expect((try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(decoded)) as? [String: Any])?["lastControlledAt"] == nil)

        #expect(TerminalRecord(info).lastControlledAt == when)
        let record = TerminalRecord(id: "t1", title: "sh", createdAt: when, lastControlledAt: when)
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(record)) == record)
        let oldRecord = #"{"id":"t1","createdAt":"2027-01-15T08:00:00Z","state":"exited"}"#
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: Data(oldRecord.utf8)).lastControlledAt == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LastControlledShellTests {
    func makeProvider(records: TerminalRecordStore? = nil) -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                           records: records))
    }

    func info(_ provider: ShellProvider, _ id: String) async -> TerminalInfo? {
        await provider.terminals().first { $0.id == id }
    }

    @Test func itIsSetWhenTheLastControllerDetachesAndClearedWhileControlled() async throws {
        let store = TerminalRecordStore()
        let provider = makeProvider(records: store)
        let batty = ClientIdentity.local("batty")
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: batty)
        let id = created.terminal.id
        #expect(await info(provider, id)?.lastControlledAt == nil)

        let observer = try await provider.attach(id, role: .observer, for: batty)
        await observer.detach()
        #expect(await info(provider, id)?.lastControlledAt == nil)

        let before = Date()
        let first = try await provider.attach(id, role: .controller, for: batty)
        #expect(await info(provider, id)?.lastControlledAt == nil)
        await first.detach()
        let detached = try #require(await info(provider, id)?.lastControlledAt)
        #expect(detached >= before && detached <= Date())
        #expect(store.record(id)?.lastControlledAt == detached)

        // A new controller clears it; one taking over from another keeps it clear.
        let second = try await provider.attach(id, role: .controller, for: batty)
        #expect(await info(provider, id)?.lastControlledAt == nil)
        let third = try await provider.attach(id, role: .controller, for: .local("kolo"))
        #expect(await info(provider, id)?.lastControlledAt == nil)
        await second.detach()
        #expect(await info(provider, id)?.lastControlledAt == nil)
        await third.detach()
        let again = try #require(await info(provider, id)?.lastControlledAt)
        #expect(again >= detached)

        // Ending the process while controlled stamps it too, and the record keeps it.
        let last = try await provider.attach(id, role: .controller, for: batty)
        try await provider.terminate(id, by: batty)
        for await frame in last.frames { if case .exited = frame { break } }
        let ended = try #require(await info(provider, id)?.lastControlledAt)
        #expect(ended >= again)
        #expect(store.record(id)?.state == .exited && store.record(id)?.lastControlledAt == ended)
        let status = await TerminalStatusLookup.statuses([id], in: provider) { _ in true }
        #expect(status.first?.record?.lastControlledAt == ended)
    }

    @Test func lastControlledByNamesTheLastControllerInRecordsAndAcrossAHandoff() async throws {
        let store = TerminalRecordStore()
        let provider = makeProvider(records: store)
        let batty = ClientIdentity.local("batty")
        let book = ClientIdentity(deviceName: "book", keyHash: String(repeating: "a", count: 64))
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: batty)
        let id = created.terminal.id
        #expect(await info(provider, id)?.lastControlledBy == nil)
        let first = try await provider.attach(id, role: .controller, for: batty)
        await first.detach()
        #expect(await info(provider, id)?.lastControlledBy == .local(client: "batty"))
        #expect(store.record(id)?.lastControlledBy == .local(client: "batty"))

        // Kept while another controls it; the hand-off's detach names that one.
        let second = try await provider.attach(id, role: .controller, for: book)
        #expect(await info(provider, id)?.lastControlledBy == .local(client: "batty"))
        let state = await provider.prepareHandoff()
        let carried = try #require(state.terminals.first?.info)
        #expect(carried.lastControlledBy == book.creator)
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try PropertyListEncoder().encode(state))
        #expect(decoded.terminals.first?.info.lastControlledBy == book.creator)
        #expect(store.record(id)?.lastControlledBy == book.creator)
        let status = await TerminalStatusLookup.statuses([id], in: provider) { _ in true }
        #expect(status.first?.record?.lastControlledBy == book.creator)
        await second.detach()
        await provider.cancelHandoff()
        let observer = try await provider.attach(id, role: .observer, for: batty)
        try await provider.terminate(id, by: batty)
        for await frame in observer.frames { if case .exited = frame { break } }

        let json = try BelfryJSON.encoder().encode(carried)
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: json).lastControlledBy == book.creator)
        let record = TerminalRecord(carried)
        #expect(try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(record)).lastControlledBy == book.creator)
    }

    /// Issue 0243: control ends at a hand-off, so the stream name is carried only as
    /// `lastControllerStream`, beside `lastControlledBy`.
    @Test func aHandoffCarriesTheLastControllerStreamName() async throws {
        let store = TerminalRecordStore()
        let provider = makeProvider(records: store)
        var batty = ClientIdentity.local("batty")
        batty.controllerStream = "0f0e0d0c-0b0a-4908-8706-050403020100"
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: batty)
        let id = created.terminal.id
        let controller = try await provider.attach(id, role: .controller, for: batty)
        #expect(await info(provider, id)?.controllerStream == batty.controllerStream)
        let state = await provider.prepareHandoff()
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try PropertyListEncoder().encode(state))
        let carried = try #require(decoded.terminals.first?.info)
        #expect(carried.controllerStream == nil && carried.lastControllerStream == batty.controllerStream)
        #expect(store.record(id)?.lastControllerStream == batty.controllerStream)
        await controller.detach()
        await provider.cancelHandoff()
        try await provider.terminate(id, by: batty)
    }

    @Test func aHandoffEndsControlAndCarriesTheTime() async throws {
        let provider = makeProvider()
        let batty = ClientIdentity.local("batty")
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: batty)
        let attachment = try await provider.attach(created.terminal.id, role: .controller, for: batty)
        let state = await provider.prepareHandoff()
        let carried = try #require(state.terminals.first?.info.lastControlledAt)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try encoder.encode(state))
        #expect(decoded.terminals.first?.info.lastControlledAt == carried)
        await attachment.detach()
        await provider.cancelHandoff()
        #expect(await info(provider, created.terminal.id)?.lastControlledAt == carried)
        let observer = try await provider.attach(created.terminal.id, role: .observer, for: batty)
        try await provider.terminate(created.terminal.id, by: batty)
        for await frame in observer.frames { if case .exited = frame { break } }
    }
}

@Suite(.timeLimit(.minutes(1))) struct LastControlledCLITests {
    @Test(arguments: CLITransport.allCases) func infoShowsWhenControlEnded(_ transport: CLITransport) async throws {
        let fixture = try await CLIFixture.make(transport)
        let created = try await fixture.create(client: "batty")
        #expect(!(await fixture.run(["info", created.id]).stdout.contains("last controlled:")))
        let attachment = try await fixture.provider.attach(created.id, role: .controller, for: .local("batty"))
        await attachment.detach()
        let when = try #require(await fixture.provider.info(created.id)?.lastControlledAt)
        let info = await fixture.run(["info", created.id])
        #expect(info.stdout.contains("last controlled: \(when.formatted(.iso8601))\n"))
        let json = await fixture.run(["info", created.id, "--json"])
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(json.stdout.utf8)).lastControlledAt != nil)
    }
}
#endif
