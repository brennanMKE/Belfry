// RunRestartOnceTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Issue 0251: a slot restart with a `requestID` is safe to repeat, and one naming the terminal it
/// replaces restarts nothing when the slot moved on.
@Suite(.timeLimit(.minutes(1))) struct RunRestartOnceTests {
    static let batty = ClientIdentity.local("batty")
    let local = RunCaller.local(RunRestartOnceTests.batty)
    let projectID = UUID().uuidString
    let tabs = [BelfryProject.Tab(title: "Server", command: "make serve"),
                BelfryProject.Tab(title: "Shell")]

    var project: BelfryProject { BelfryProject(id: projectID, name: "Belfry", folder: "/tmp/belfry", tabs: tabs) }
    var serverHash: String { ProjectRuns.commandsHash([(tabs[0].id, "make serve")]) }

    func store(_ provider: any PTYProvider, url: URL? = nil) throws -> RunStore {
        try RunStore(url: url, provider: provider, limiter: TerminalLimiter())
    }

    func restart(_ id: String?, replaces: String? = nil) -> RunRestartRequest {
        RunRestartRequest(commandsHash: serverHash, requestID: id, replaces: replaces)
    }

    /// Starts the Project and exits its server, whose terminal id it returns.
    func exitedServer(_ runs: RunStore, _ provider: EchoProvider) async throws -> String {
        let start = RunStartRequest(definition: RunDefinition(inline: project.json), commandsHash: ProjectRuns.commandsHash(for: project))
        let run = try await runs.start(projectID, start, for: local).run
        let server = try #require(run.slots[0].terminal)
        await provider.update(server) { $0.state = .exited(code: 1) }
        return server
    }

    func wire(_ status: RunStatus) throws -> RunStatus {
        try BelfryJSON.decoder().decode(RunStatus.self, from: try BelfryJSON.encoder().encode(status))
    }

    func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-restarts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    func refusal(_ body: () async throws -> some Any) async -> (status: Int, body: RunRefusal)? {
        do {
            _ = try await body()
            return nil
        } catch let error as RunStoreError {
            return error.refusal
        } catch {
            Issue.record("unexpected \(error)")
            return nil
        }
    }

    @Test func aRepeatAnswersTheFirstRestartAndStartsNothing() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let server = try await exitedServer(runs, provider)
        let first = try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local)
        #expect(first.slots[0].terminal != server && first.slots[0].state == .running)
        let again = try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local)
        #expect(again == first)
        #expect(await provider.typed == ["make serve\n", "make serve\n"])
        #expect(await provider.terminals().count == 3)
        // Without an id the running slot is refused as before.
        let plain = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil), for: local) }
        #expect(plain?.body.reason == RunRefusal.Reason.slotRunning)
    }

    @Test func aStartsIdIsNotARestartsId() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let start = RunStartRequest(definition: RunDefinition(inline: project.json), commandsHash: ProjectRuns.commandsHash(for: project),
                                    requestID: "same")
        let run = try await runs.start(projectID, start, for: local).run
        let server = try #require(run.slots[0].terminal)
        await provider.update(server) { $0.state = .exited(code: 1) }
        let restarted = try await runs.restart(projectID, slot: tabs[0].id, restart("same"), for: local)
        #expect(restarted.slots[0].terminal != server && restarted.membersRevision == 2)
        #expect(await provider.typed.count == 2)
        #expect(try await runs.start(projectID, start, for: local).run.id == run.id)
        let starts = await runs.exportStarts(), restarts = await runs.exportRestarts()
        #expect(starts.map(\.requestID) == ["same"] && restarts.map(\.slot) == [tabs[0].id])
    }

    @Test(arguments: ["", "has space", String(repeating: "a", count: 129)])
    func anInvalidIdIsRefused(_ id: String) async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        _ = try await exitedServer(runs, provider)
        let refused = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(id), for: local) }
        #expect(refused?.status == 400 && refused?.body.code == BelfryErrorCode.invalidRequest)
        #expect(await provider.terminals().count == 2)
    }

    @Test func aRestartRefusedBeforeCreatingIsForgotten() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        _ = try await exitedServer(runs, provider)
        let unapproved = await refusal {
            try await runs.restart(projectID, slot: tabs[0].id, RunRestartRequest(requestID: "r1"), for: local)
        }
        #expect(unapproved?.body.reason == RunRefusal.Reason.commands)
        let restarted = try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local)
        #expect(restarted.slots[0].state == .running)
        #expect(await provider.typed.count == 2)
    }

    @Test func aRestartThatCouldNotStoreItsRunKeepsItsFailure() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        _ = try await exitedServer(runs, provider)
        await runs.setFailsSaves(true)
        let failed = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local) }
        #expect(failed?.status == 500)
        await runs.setFailsSaves(false)
        let again = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local) }
        #expect(again?.status == 500 && again?.body == failed?.body)
        #expect(await provider.typed.count == 2)
        #expect(await provider.terminals().count == 3)
    }

    // MARK: - replaces

    @Test func aRestartNamingItsTerminalRestartsNothingOnceTheSlotMoved() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let server = try await exitedServer(runs, provider)
        let empty = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: ""), for: local) }
        #expect(empty?.status == 409 && empty?.body.reason == RunRefusal.Reason.slotMoved)
        let wrong = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: "nope"), for: local) }
        #expect(wrong?.status == 409 && wrong?.body.reason == RunRefusal.Reason.slotMoved)
        #expect(await provider.typed.count == 1)

        let restarted = try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: server.uppercased()), for: local)
        let next = try #require(restarted.slots[0].terminal)
        #expect(next != server)
        // The lost answer's retry: the slot holds the new terminal, so nothing starts.
        let retry = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: server), for: local) }
        #expect(retry?.status == 409 && retry?.body.reason == RunRefusal.Reason.slotMoved)
        await provider.update(next) { $0.state = .exited(code: 0) }
        let retryExited = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: server), for: local) }
        #expect(retryExited?.body.reason == RunRefusal.Reason.slotMoved)
        #expect(await provider.typed.count == 2)
        #expect(await provider.terminals().count == 3)
    }

    /// `replaces: ""` says the client read the slot empty.
    @Test func aRestartNamingNoTerminalStartsAnEmptySlotOnce() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let labels = [ProjectRuns.projectLabel: projectID.lowercased(), ProjectRuns.slotLabel: tabs[1].id]
        let shell = try await provider.create(CreateTerminalRequest(labels: labels), for: Self.batty).terminal.id
        let start = RunStartRequest(definition: RunDefinition(inline: project.json), commandsHash: ProjectRuns.commandsHash(for: project),
                                    adopt: true)
        let adopted = try await runs.start(projectID, start, for: local).run
        #expect(adopted.slots.map(\.terminal) == [nil, shell])

        let restarted = try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: ""), for: local)
        let server = try #require(restarted.slots[0].terminal)
        #expect(await provider.typed == ["make serve\n"])
        let again = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: ""), for: local) }
        #expect(again?.status == 409 && again?.body.reason == RunRefusal.Reason.slotMoved)
        await provider.update(server) { $0.state = .exited(code: 0) }
        let exited = await refusal { try await runs.restart(projectID, slot: tabs[0].id, restart(nil, replaces: ""), for: local) }
        #expect(exited?.body.reason == RunRefusal.Reason.slotMoved)
        #expect(await provider.typed.count == 1)
        #expect(try await runs.status(projectID, for: local).slots[0].terminal == server)
    }

    // MARK: - Server restart and hand-off

    @Test func theAnswerOutlastsAServerRestart() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let runs = try store(provider, url: url)
        _ = try await exitedServer(runs, provider)
        let first = try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local)
        let data = try #require(try PrivateFile.read(folder.appending(path: RunStore.startsFileName)))
        let file = try BelfryJSON.decoder().decode(StoredRunStarts.self, from: data)
        #expect(file.starts.isEmpty && file.restarts?.map(\.requestID) == ["r1"])

        let restarted = try store(provider, url: url)
        let repeated = try await restarted.restart(projectID, slot: tabs[0].id, restart("r1"), for: local)
        var fromDisk = try wire(first)
        for index in fromDisk.slots.indices { fromDisk.slots[index].command = nil }
        #expect(first.slots[0].command == "make serve")
        #expect(repeated == fromDisk)
        #expect(await provider.typed.count == 2)
        #expect(await provider.terminals().count == 3)
    }

    @Test func aRestartCutOffWhileCreatingIsRefusedAfterAServerRestart() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate), url: url)
        _ = try await exitedServer(runs, inner)
        await gate.arm(.create)
        let first = Task { try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local) }
        await gate.arrival()

        // The server stopped here: the pending entry is on disk.
        let fresh = EchoProvider()
        let restarted = try store(fresh, url: url)
        let refused = await refusal { try await restarted.restart(projectID, slot: tabs[0].id, restart("r1"), for: local) }
        #expect(refused?.status == 409 && refused?.body.reason == RunRefusal.Reason.interrupted)
        #expect(await fresh.typed.isEmpty)
        #expect(await fresh.terminals().isEmpty)

        await gate.open()
        _ = try await first.value
    }

    @Test func aHandOffCarriesRestartsApartFromStarts() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        _ = try await exitedServer(runs, provider)
        let first = try await runs.restart(projectID, slot: tabs[0].id, restart("r1"), for: local)
        #expect(await runs.exportStarts().isEmpty)
        let exported = await runs.exportRestarts()
        #expect(exported.count == 1 && exported[0].restarted == first && exported[0].slot == tabs[0].id)

        let next = try store(provider)
        let pending = RememberedRunStart(caller: CreateOnce.callerKey(Self.batty), requestID: "r2", age: 1,
                                         projectId: projectID.lowercased(), runID: first.id, slot: tabs[0].id)
        #expect(await next.restoreStarts(exported + [pending], elapsed: 1) == 2)
        #expect(try await next.restart(projectID, slot: tabs[0].id, restart("r1"), for: local) == first)
        let cutOff = await refusal { try await next.restart(projectID, slot: tabs[0].id, restart("r2"), for: local) }
        #expect(cutOff?.body.reason == RunRefusal.Reason.interrupted)
        // A restart's id never answers a start.
        #expect(await next.exportStarts().isEmpty)
        #expect(await provider.typed.count == 2)
    }
}
