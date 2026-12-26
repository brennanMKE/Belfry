// RunRestartSizeTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Issue 0254: a slot reports the folder a restart starts it in, and a restart takes the client
/// and grid a start takes.
@Suite(.timeLimit(.minutes(1))) struct RunRestartSizeTests {
    let caller = RunCaller.local(ClientIdentity(deviceName: "Mac"))
    let projectID = UUID().uuidString
    let tabs = [BelfryProject.Tab(title: "Server", folder: "web", command: "make serve"),
                BelfryProject.Tab(title: "Shell")]

    var project: BelfryProject { BelfryProject(id: projectID, name: "Belfry", folder: "/tmp/belfry", tabs: tabs) }
    var serverHash: String { ProjectRuns.commandsHash([(tabs[0].id, "make serve")]) }

    func started(_ provider: EchoProvider) async throws -> (RunStore, RunStatus) {
        let runs = try RunStore(url: nil, provider: provider, limiter: TerminalLimiter())
        let start = RunStartRequest(definition: RunDefinition(inline: project.json), commandsHash: ProjectRuns.commandsHash(for: project),
                                    columns: 100, rows: 30)
        let run = try await runs.start(projectID, start, for: caller).run
        await provider.update(try #require(run.slots[0].terminal)) { $0.state = .exited(code: 1) }
        return (runs, run)
    }

    func info(_ provider: EchoProvider, _ id: String?) async throws -> TerminalInfo {
        try #require(await provider.terminals().first { $0.id == id })
    }

    @Test func aSlotReportsTheFolderARestartStartsIn() async throws {
        let (_, run) = try await started(EchoProvider())
        #expect(run.slots.map(\.folder) == ["/tmp/belfry/web", "/tmp/belfry"])
        let wire = try BelfryJSON.decoder().decode(RunStatus.self, from: try BelfryJSON.encoder().encode(run))
        #expect(wire.slots.map(\.folder) == ["/tmp/belfry/web", "/tmp/belfry"])
    }

    @Test func aRestartStartsItsTerminalAtTheSizeAndClientItNames() async throws {
        let provider = EchoProvider()
        let (runs, _) = try await started(provider)
        let request = RunRestartRequest(commandsHash: serverHash, client: "batty.tab", columns: 132, rows: 43)
        let status = try await runs.restart(projectID, slot: tabs[0].id, request, for: caller)
        let made = try await info(provider, status.slots[0].terminal)
        #expect(made.columns == 132 && made.rows == 43 && made.client == "batty.tab")
        #expect(made.workingDirectory == "/tmp/belfry/web" && status.slots[0].folder == "/tmp/belfry/web")
    }

    @Test func aRestartWithoutASizeStartsAtTheDefault() async throws {
        let provider = EchoProvider()
        let (runs, _) = try await started(provider)
        let status = try await runs.restart(projectID, slot: tabs[0].id, RunRestartRequest(commandsHash: serverHash), for: caller)
        let made = try await info(provider, status.slots[0].terminal)
        #expect(made.columns == 80 && made.rows == 24 && made.client == nil)
    }

    @Test func aRepeatAnswersTheFirstRestartWhateverSizeItNames() async throws {
        let provider = EchoProvider()
        let (runs, _) = try await started(provider)
        let first = try await runs.restart(projectID, slot: tabs[0].id,
                                           RunRestartRequest(commandsHash: serverHash, requestID: "r1", columns: 132, rows: 43), for: caller)
        let again = try await runs.restart(projectID, slot: tabs[0].id,
                                           RunRestartRequest(commandsHash: serverHash, requestID: "r1", columns: 90, rows: 20), for: caller)
        #expect(again == first)
        #expect(await provider.terminals().count == 3)
        let made = try await info(provider, first.slots[0].terminal)
        #expect(made.columns == 132 && made.rows == 43)
    }

    @Test func aMalformedClientIsRefusedAndStartsNothing() async throws {
        let provider = EchoProvider()
        let (runs, _) = try await started(provider)
        let refused = await #expect(throws: PTYProviderError.self) {
            try await runs.restart(projectID, slot: tabs[0].id, RunRestartRequest(commandsHash: serverHash, client: "Not Valid"), for: caller)
        }
        guard case .invalidRequest = refused else { Issue.record("not refused as invalid: \(String(describing: refused))"); return }
        #expect(await provider.terminals().count == 2)
    }

    @Test func olderBodiesDecodeWithoutTheNewFields() throws {
        let slot = try BelfryJSON.decoder().decode(RunSlot.self, from: Data(#"{"slot":"a","state":"empty"}"#.utf8))
        #expect(slot.folder == nil)
        let request = try BelfryJSON.decoder().decode(RunRestartRequest.self, from: Data(#"{"commands":false}"#.utf8))
        #expect(request == RunRestartRequest(commands: false))
        let sized = try BelfryJSON.decoder().decode(RunRestartRequest.self, from: Data(#"{"client":"batty","columns":120,"rows":40}"#.utf8))
        #expect(sized == RunRestartRequest(client: "batty", columns: 120, rows: 40))
    }
}
