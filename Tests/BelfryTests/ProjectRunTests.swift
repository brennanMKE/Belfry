// ProjectRunTests.swift

@testable import BelfryCLIKit
import BelfryIdentity
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Issue 0186: running Projects.
@Suite(.timeLimit(.minutes(1))) struct ProjectRunTests {
    static let batty = ClientIdentity.local("batty")
    let local = RunCaller.local(ProjectRunTests.batty)
    let projectID = UUID().uuidString
    let tabs = [BelfryProject.Tab(title: "Server", folder: "srv", command: "make serve"),
                BelfryProject.Tab(title: "Tests", command: "swift test"),
                BelfryProject.Tab(title: "Shell")]

    var project: BelfryProject {
        BelfryProject(id: projectID, name: "Belfry", folder: "/tmp/belfry", color: "#336699", icon: .init(symbol: "bell"), tabs: tabs)
    }

    var inline: RunDefinition { RunDefinition(inline: project.json) }
    var hash: String { ProjectRuns.commandsHash(for: project) }

    func store(_ provider: EchoProvider = EchoProvider(), url: URL? = nil, documents: DocumentStore? = nil) throws -> RunStore {
        try RunStore(url: url, provider: provider, limiter: TerminalLimiter(), documents: documents)
    }

    func device(_ name: String, _ hex: Character, _ permissions: DevicePermissions) -> RunCaller {
        .device(Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: hex, count: 64)), name: name, pairedAt: Date(),
                                            permissions: permissions)))
    }

    func refusal(_ body: () async throws -> some Any) async -> RunRefusal? {
        do {
            _ = try await body()
            return nil
        } catch let error as RunStoreError {
            return error.refusal.body
        } catch {
            Issue.record("unexpected \(error)")
            return nil
        }
    }

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func theHashIsDefinedOnSlotsAndCommandsInOrder() {
        #expect(ProjectRuns.commandsHash([]) == Self.sha256("belfry.commands/1\n"))
        #expect(ProjectRuns.commandsHash([("a", "ls")]) != ProjectRuns.commandsHash([("a", "ls\n")]))
        #expect(ProjectRuns.commandsHash([("a", "b"), ("c", "d")]) != ProjectRuns.commandsHash([("c", "d"), ("a", "b")]))
        #expect(ProjectRuns.commandsHash([("a:1", "b")]) != ProjectRuns.commandsHash([("a", "1:b")]))
        // The documented canonical form, hashed independently.
        let text = "belfry.commands/1\n2:s1\n4:make\n"
        #expect(ProjectRuns.commandsHash([("s1", "make")]) == Self.sha256(text))
        #expect(hash == ProjectRuns.commandsHash([(tabs[0].id, "make serve"), (tabs[1].id, "swift test")]))
    }

    @Test func startRunsEachCommandOnceAndARepeatRunsNothing() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let started = try await runs.start(projectID, RunStartRequest(definition: inline, commandsHash: hash, client: "batty"), for: local)
        #expect(started.started && !started.adopted)
        #expect(started.run.state == .running && started.run.membersRevision == 1)
        #expect(started.run.slots.map(\.slot) == tabs.map(\.id))
        #expect(started.run.slots.map(\.title) == ["Server", "Tests", "Shell"])
        #expect(started.results.map(\.status) == [201, 201, 201])
        #expect(started.run.snapshot == RunSnapshotSummary(name: "Belfry", color: "#336699", icon: RunIcon(symbol: "bell"),
                                                           folder: "/tmp/belfry", tabs: 3))
        #expect(await provider.typed == ["make serve\n", "swift test\n"])
        let terminals = await provider.terminals()
        #expect(terminals.count == 3)
        let server = try #require(terminals.first { $0.labels[ProjectRuns.slotLabel] == tabs[0].id })
        #expect(server.workingDirectory == "/tmp/belfry/srv" && server.purpose == .interactive && server.description == "Server")
        #expect(server.labels[ProjectRuns.runLabel] == started.run.id && server.labels[ProjectRuns.projectLabel] == projectID.lowercased())
        #expect(server.client == "batty")

        let again = try await runs.start(projectID, RunStartRequest(definition: inline, commandsHash: hash), for: local)
        #expect(!again.started && again.run.id == started.run.id && again.results.isEmpty)
        let typedCount = await provider.typed.count, terminalCount = await provider.terminals().count
        #expect(typedCount == 2 && terminalCount == 3)
    }

    @Test func concurrentStartsCreateOnce() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let request = RunStartRequest(definition: inline, commandsHash: hash)
        async let first = runs.start(projectID, request, for: local)
        async let second = runs.start(projectID, request, for: local)
        let results = try await [first, second]
        #expect(results.map(\.started).sorted { !$0 && $1 } == [false, true])
        #expect(Set(results.map(\.run.id)).count == 1)
        let typedCount = await provider.typed.count, terminalCount = await provider.terminals().count
        #expect(typedCount == 2 && terminalCount == 3)
    }

    @Test func approvalRefusesAChangedDefinitionOrCommands() async throws {
        let provider = EchoProvider()
        let documents = try DocumentStore(folder: nil, checks: DocumentStore.standardChecks)
        let runs = try store(provider, documents: documents)
        let put = try await documents.put(DocumentPutParams(collection: BelfryProject.collection, id: projectID, body: project.json,
                                                            ifAbsent: true, writeId: "w1"), by: .local("batty"))

        let missing = await refusal { try await runs.start(projectID, RunStartRequest(definition: RunDefinition(revision: put.revision)), for: local) }
        #expect(missing?.code == BelfryErrorCode.conflict && missing?.reason == RunRefusal.Reason.commands)
        let wrong = await refusal {
            try await runs.start(projectID, RunStartRequest(definition: RunDefinition(revision: put.revision),
                                                            commandsHash: ProjectRuns.commandsHash([("x", "rm -rf /")])), for: local)
        }
        #expect(wrong?.reason == RunRefusal.Reason.commands)

        var changed = project
        changed.tabs[1].command = "swift test --parallel"
        let second = try await documents.put(DocumentPutParams(collection: BelfryProject.collection, id: projectID, body: changed.json,
                                                               ifRevision: put.revision, writeId: "w2"), by: .local("batty"))
        let stale = await refusal { try await runs.start(projectID, RunStartRequest(definition: RunDefinition(revision: put.revision), commandsHash: hash), for: local) }
        #expect(stale?.reason == RunRefusal.Reason.changed && stale?.revision == second.revision)
        let oldHash = await refusal {
            try await runs.start(projectID, RunStartRequest(definition: RunDefinition(revision: second.revision), commandsHash: hash), for: local)
        }
        #expect(oldHash?.reason == RunRefusal.Reason.commands)
        let nothingTyped = await provider.typed.isEmpty, nothingMade = await provider.terminals().isEmpty
        #expect(nothingTyped && nothingMade)

        let started = try await runs.start(projectID, RunStartRequest(definition: RunDefinition(revision: second.revision),
                                                                      commandsHash: ProjectRuns.commandsHash(for: changed)), for: local)
        #expect(started.run.snapshot.revision == second.revision)
        #expect(await provider.typed == ["make serve\n", "swift test --parallel\n"])
    }

    @Test func aRunStartsThroughAnIDInAnotherCase() async throws {
        let provider = EchoProvider()
        let documents = try DocumentStore(folder: nil, checks: DocumentStore.standardChecks)
        let runs = try store(provider, documents: documents)
        let upper = projectID.uppercased(), lower = projectID.lowercased()
        let put = try await documents.put(DocumentPutParams(collection: BelfryProject.collection, id: upper, body: project.json,
                                                            ifAbsent: true, writeId: "w1"), by: .local("belfry"))
        var lowered = project
        lowered.id = lower
        let duplicate = await storeError {
            _ = try await documents.put(DocumentPutParams(collection: BelfryProject.collection, id: lower, body: lowered.json,
                                                          ifAbsent: true, writeId: "w2"), by: .local("batty"))
        }
        #expect(duplicate == .conflict(reason: DataErrorReason.duplicateId, revision: put.revision))
        lowered.name = "Belfry 2"
        let updated = try await documents.put(DocumentPutParams(collection: BelfryProject.collection, id: lower, body: lowered.json,
                                                                ifRevision: put.revision, writeId: "w3"), by: .local("batty"))
        #expect(updated.id == upper)

        let started = try await runs.start(lower, RunStartRequest(definition: RunDefinition(revision: updated.revision), commandsHash: hash),
                                           for: local)
        #expect(started.started && started.run.projectId == lower && started.run.snapshot.name == "Belfry 2")
        let again = try await runs.start(upper, RunStartRequest(definition: RunDefinition(revision: updated.revision), commandsHash: hash),
                                         for: local)
        #expect(!again.started && again.run.id == started.run.id)
        #expect(await provider.typed == ["make serve\n", "swift test\n"])
    }

    @Test func commandsFalseOpensTheShellsWithoutTypingOrAHash() async throws {
        let provider = EchoProvider()
        let started = try await store(provider).start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        #expect(started.started && started.run.slots.count == 3)
        #expect(await provider.typed.isEmpty)
    }

    @Test func anInlineDefinitionIsChecked() async throws {
        let runs = try store()
        let other = await refusal {
            try await runs.start(UUID().uuidString, RunStartRequest(definition: inline, commandsHash: hash), for: local)
        }
        #expect(other?.code == BelfryErrorCode.invalidRequest && other?.error.contains("Project id") == true)
        var bad = project
        bad.tabs[0].folder = "../outside"
        let invalid = await refusal {
            try await runs.start(projectID, RunStartRequest(definition: RunDefinition(inline: bad.json), commandsHash: hash), for: local)
        }
        #expect(invalid?.error.contains("tabs[0].folder") == true)
        let neither = await refusal { try await runs.start(projectID, RunStartRequest(definition: RunDefinition()), for: local) }
        #expect(neither?.code == BelfryErrorCode.invalidRequest)
    }

    @Test func labelledTerminalsWithoutARunAreRefusedUnlessAdopted() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        func make(_ labels: [String: String], by client: ClientIdentity = ProjectRunTests.batty) async throws -> String {
            try await provider.create(CreateTerminalRequest(labels: labels), for: client).terminal.id
        }
        let first = try await make([ProjectRuns.legacyProjectLabel: projectID, ProjectRuns.legacySlotLabel: tabs[0].id])
        let duplicate = try await make([ProjectRuns.legacyProjectLabel: projectID, ProjectRuns.legacySlotLabel: tabs[0].id])
        let unslotted = try await make([ProjectRuns.legacyProjectLabel: projectID])
        let elsewhere = try await make([ProjectRuns.legacyProjectLabel: UUID().uuidString])

        let refused = await refusal { try await runs.start(projectID, RunStartRequest(definition: inline, commandsHash: hash), for: local) }
        #expect(refused?.reason == RunRefusal.Reason.running && Set(refused?.terminals ?? []) == [first, duplicate, unslotted])

        let adopted = try await runs.start(projectID, RunStartRequest(definition: inline, adopt: true), for: local)
        #expect(adopted.started && adopted.adopted && adopted.results.isEmpty)
        #expect(await provider.typed.isEmpty)
        let slots = adopted.run.slots
        #expect(slots.count == 5)
        #expect(slots[0].slot == tabs[0].id && slots[0].terminal == first && slots[0].state == .running)
        #expect(slots[1].state == .empty && slots[2].state == .empty)
        #expect(Set(slots[3...].compactMap(\.terminal)) == [duplicate, unslotted])
        #expect(!slots[3...].contains { tabs.map(\.id).contains($0.slot) })
        let labels = await provider.info(duplicate)?.labels ?? [:]
        #expect(labels[ProjectRuns.runLabel] == adopted.run.id && labels[ProjectRuns.slotLabel] == slots[3].slot)
        #expect(await provider.info(elsewhere)?.labels[ProjectRuns.runLabel] == nil)
    }

    @Test func adoptingRefusesTerminalsTheCallerCantControl() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let theirs = try await provider.create(CreateTerminalRequest(labels: [ProjectRuns.legacyProjectLabel: projectID]),
                                               for: ClientIdentity(deviceName: "other", keyHash: String(repeating: "b", count: 64)))
        let mine = device("me", "a", [.controlOwn, .observeOthers])
        let refused = await refusal { try await runs.start(projectID, RunStartRequest(definition: inline, adopt: true), for: mine) }
        #expect(refused?.code == BelfryErrorCode.notPermitted && refused?.terminals == [theirs.terminal.id])
        let both = device("me", "a", [.controlOwn, .controlOthers])
        #expect(try await runs.start(projectID, RunStartRequest(definition: inline, adopt: true), for: both).adopted)
    }

    /// Issue 0244.
    @Test func adoptOnlyAdoptsRunningTerminalsAndOtherwiseStartsNothing() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let request = RunStartRequest(definition: inline, commandsHash: hash, adoptOnly: true)
        let nothing = await refusal { try await runs.start(projectID, request, for: local) }
        #expect(nothing?.code == BelfryErrorCode.conflict && nothing?.reason == RunRefusal.Reason.nothingToAdopt)
        let stale = RunStartRequest(definition: RunDefinition(revision: 7), commandsHash: String(repeating: "0", count: 64), adoptOnly: true)
        #expect(await refusal { try await runs.start(projectID, stale, for: local) }?.reason == RunRefusal.Reason.nothingToAdopt)
        #expect(await provider.terminals().isEmpty)
        #expect(await provider.typed.isEmpty)
        await #expect(throws: RunStoreError.self) { try await runs.status(projectID, for: local) }

        let running = try await provider.create(CreateTerminalRequest(labels: [ProjectRuns.legacyProjectLabel: projectID,
                                                                               ProjectRuns.legacySlotLabel: tabs[0].id]),
                                                for: Self.batty).terminal.id
        let adopted = try await runs.start(projectID, request, for: local)
        #expect(adopted.started && adopted.adopted && adopted.results.isEmpty)
        #expect(adopted.run.slots[0].terminal == running && adopted.run.slots[0].state == .running)
        #expect(await provider.terminals().count == 1)
        #expect(await provider.typed.isEmpty)
        let fromArrangement = RunStartRequest(from: ProjectRuns.fromArrangement, adoptOnly: true)
        #expect(await refusal { try await runs.start(projectID, fromArrangement, for: local) }?.code == BelfryErrorCode.invalidRequest)
    }

    /// Issue 0253: an end's terminals take a while to exit; a start meanwhile doesn't adopt them.
    @Test func aStartAfterAnEndLeavesOutTheTerminalsBeingEnded() async throws {
        let provider = EchoProvider()
        await provider.setSlowExits(true)
        let runs = try store(provider)
        let first = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let old = Set(first.slots.compactMap(\.terminal))
        let end = try await runs.end(projectID, membersRevision: first.membersRevision, for: local)
        #expect(end.state == .ended)
        #expect(await provider.terminals().filter { $0.state == .running }.count == 3)
        #expect(await provider.endingTerminals() == old)

        let adoptOnly = RunStartRequest(definition: inline, commandsHash: hash, adoptOnly: true)
        #expect(await refusal { try await runs.start(projectID, adoptOnly, for: local) }?.reason == RunRefusal.Reason.nothingToAdopt)
        let handedOff = try store(provider)
        #expect(await refusal { try await handedOff.start(projectID, adoptOnly, for: local) }?.reason == RunRefusal.Reason.nothingToAdopt)

        let again = try await runs.start(projectID, RunStartRequest(definition: inline, commandsHash: hash, adopt: true), for: local)
        #expect(again.started && !again.adopted && again.run.id != first.id)
        let fresh = Set(again.run.slots.compactMap(\.terminal))
        #expect(fresh.count == 3 && fresh.isDisjoint(with: old))
        #expect(again.run.slots.allSatisfy { $0.state == .running })

        await provider.finishEnding()
        let status = try await runs.status(projectID, for: local)
        #expect(status.id == again.run.id && status.state == .running && Set(status.slots.compactMap(\.terminal)) == fresh)
        #expect(try await runs.start(projectID, adoptOnly, for: local).started == false)
    }

    /// Issue 0253: terminals an end asked to end are left out even when the provider doesn't say so.
    @Test func aStartLeavesOutTerminalsItsStoreEndedWithoutTheProvidersWord() async throws {
        let provider = EchoProvider()
        await provider.setSlowExits(true, reported: false)
        let runs = try store(provider)
        let first = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        _ = try await runs.end(projectID, membersRevision: first.membersRevision, for: local)
        let adoptOnly = RunStartRequest(definition: inline, commandsHash: hash, adoptOnly: true)
        #expect(await refusal { try await runs.start(projectID, adoptOnly, for: local) }?.reason == RunRefusal.Reason.nothingToAdopt)
        let plain = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        #expect(plain.started && !plain.adopted)
    }

    /// Issue 0253: a terminal being ended can't join the next run, though it keeps its labels.
    @Test(arguments: [true, false]) func terminalsBeingEndedCantJoinTheNextRun(reported: Bool) async throws {
        let provider = EchoProvider()
        await provider.setSlowExits(true, reported: reported)
        let runs = try store(provider)
        let first = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let old = first.slots.compactMap(\.terminal).sorted()
        _ = try await runs.end(projectID, membersRevision: first.membersRevision, for: local)
        let next = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        #expect(next.id != first.id)
        let refused = await refusal { try await runs.addMembers(projectID, RunMembersRequest(terminals: old), for: local) }
        #expect(refused?.code == BelfryErrorCode.conflict && refused?.reason == RunRefusal.Reason.notRunning && refused?.terminals == old)

        // One ended by itself (DELETE /v1/terminals/{id}), not by an end.
        let labels = [ProjectRuns.projectLabel: projectID.lowercased(), ProjectRuns.slotLabel: tabs[0].id]
        let single = try await provider.create(CreateTerminalRequest(labels: labels), for: Self.batty).terminal.id
        try await provider.terminate(single, by: Self.batty)
        let alone = await refusal { try await runs.addMembers(projectID, RunMembersRequest(terminals: [single]), for: local) }
        if reported {
            #expect(alone?.reason == RunRefusal.Reason.notRunning && alone?.terminals == [single])
        } else {
            #expect(alone == nil)
        }
        let status = try await runs.status(projectID, for: local)
        #expect(Set(status.slots.compactMap(\.terminal)).isDisjoint(with: old))
        #expect(status.membersRevision == next.membersRevision + (reported ? 0 : 1))
    }

    /// Issue 0253: a terminal that ends while a start reads the terminals is never adopted, whether
    /// it finished before the list or between the list and the provider's word on ending.
    @Test(arguments: [0, 1]) func aTerminalEndingWhileAStartReadsIsNotAdopted(skipping: Int) async throws {
        let provider = EchoProvider()
        await provider.setSlowExits(true)
        let runs = try store(provider)
        var made: [String] = []
        for tab in tabs.prefix(2) {
            let labels = [ProjectRuns.projectLabel: projectID.lowercased(), ProjectRuns.slotLabel: tab.id]
            made.append(try await provider.create(CreateTerminalRequest(labels: labels), for: Self.batty).terminal.id)
        }
        try await provider.terminate(made[0], by: Self.batty)
        await provider.runBeforeEndingQuery(skipping: skipping) { await provider.finishEnding() }
        let started = try await runs.start(projectID, RunStartRequest(definition: inline, commandsHash: hash, adopt: true), for: local)
        #expect(started.started && started.adopted)
        #expect(started.run.slots.compactMap(\.terminal) == [made[1]])
        #expect(await provider.info(made[0])?.state == .exited(code: 0))
    }

    @Test func terminalsJoinByTheirRunLabelOrTheMembersRoute() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let tier = LocalTier(provider: provider, runs: runs)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let slot = UUID().uuidString
        let created = try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id, ProjectRuns.slotLabel: slot],
                                                                  purpose: .interactive), for: Self.batty)
        var status = try await runs.status(projectID, for: local)
        #expect(status.membersRevision == 2 && status.slots.last?.slot == slot && status.slots.last?.terminal == created.terminal.id)
        #expect(await provider.info(created.terminal.id)?.labels[ProjectRuns.projectLabel] == projectID.lowercased())

        let unknownRun = await refusal { try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: "nope"]), for: Self.batty) }
        #expect(unknownRun?.reason == RunRefusal.Reason.notRunning)

        let older = try await provider.create(CreateTerminalRequest(labels: [ProjectRuns.legacyProjectLabel: projectID,
                                                                             ProjectRuns.legacySlotLabel: tabs[0].id]), for: Self.batty)
        let stranger = try await provider.create(CreateTerminalRequest(), for: Self.batty)
        let unlabelled = await refusal { try await runs.addMembers(projectID, RunMembersRequest(terminals: [stranger.terminal.id]), for: local) }
        #expect(unlabelled?.code == BelfryErrorCode.conflict && unlabelled?.terminals == [stranger.terminal.id])
        status = try await runs.addMembers(projectID, RunMembersRequest(terminals: [older.terminal.id]), for: local)
        #expect(status.membersRevision == 3 && status.slots.count == 5)
        let joined = try #require(status.slots.last)
        #expect(joined.terminal == older.terminal.id && joined.slot != tabs[0].id)
    }

    @Test func anExitedSlotIsShownAndRestartedAlone() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commandsHash: hash), for: local).run
        let server = try #require(run.slots[0].terminal)
        await provider.update(server) { $0.state = .exited(code: 3) }
        var status = try await runs.status(projectID, for: local)
        #expect(status.state == .running && status.slots[0].state == .exited && status.slots[0].exitCode == 3)
        #expect(status.slots[1].state == .running)

        let unapproved = await refusal { try await runs.restart(projectID, slot: tabs[0].id, RunRestartRequest(), for: local) }
        #expect(unapproved?.reason == RunRefusal.Reason.commands)
        let wholeHash = await refusal { try await runs.restart(projectID, slot: tabs[0].id, RunRestartRequest(commandsHash: hash), for: local) }
        #expect(wholeHash?.reason == RunRefusal.Reason.commands)
        let running = await refusal { try await runs.restart(projectID, slot: tabs[1].id, RunRestartRequest(commands: false), for: local) }
        #expect(running?.reason == RunRefusal.Reason.slotRunning)

        status = try await runs.restart(projectID, slot: tabs[0].id,
                                        RunRestartRequest(commandsHash: ProjectRuns.commandsHash([(tabs[0].id, "make serve")])), for: local)
        #expect(status.slots[0].state == .running && status.slots[0].terminal != server && status.membersRevision == 2)
        #expect(await provider.typed == ["make serve\n", "swift test\n", "make serve\n"])

        let shell = try #require(status.slots[2].terminal)
        let stillRunning = await refusal { try await runs.removeSlot(projectID, slot: tabs[2].id, for: local) }
        #expect(stillRunning?.reason == RunRefusal.Reason.slotRunning)
        try await provider.terminate(shell, by: Self.batty)
        status = try await runs.removeSlot(projectID, slot: tabs[2].id, for: local)
        #expect(status.slots.map(\.slot) == [tabs[0].id, tabs[1].id] && status.membersRevision == 3)
    }

    @Test func theArrangementIsConditionalAndRetriesByWriteID() async throws {
        let runs = try store()
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        #expect(run.arrangementRevision == 0 && run.arrangement == nil)
        let first = try await runs.putArrangement(projectID, RunArrangementPut(arrangement: #"{"panes":[1]}"#, ifRevision: 0, writeId: "a1"),
                                                  for: local)
        #expect(first == RunArrangementResult(run: run.id, arrangementRevision: 1))
        #expect(try await runs.putArrangement(projectID, RunArrangementPut(arrangement: #"{"panes":[1]}"#, ifRevision: 0, writeId: "a1"),
                                              for: local) == first)
        let stale = await refusal {
            try await runs.putArrangement(projectID, RunArrangementPut(arrangement: #"{"panes":[2]}"#, ifRevision: 0, writeId: "b1"), for: local)
        }
        #expect(stale?.reason == RunRefusal.Reason.arrangement && stale?.revision == 1)
        _ = try await runs.putArrangement(projectID, RunArrangementPut(arrangement: #"{"panes":[2]}"#, ifRevision: 1, writeId: "b1"), for: local)
        let late = await refusal {
            try await runs.putArrangement(projectID, RunArrangementPut(arrangement: #"{"panes":[1]}"#, ifRevision: 0, writeId: "a1"), for: local)
        }
        #expect(late?.reason == RunRefusal.Reason.arrangement && late?.revision == 2)
        #expect(try await runs.status(projectID, for: local).arrangement == #"{"panes":[2]}"#)

        let big = "\"" + String(repeating: "x", count: ProjectRuns.maxArrangementBytes) + "\""
        #expect(await refusal { try await runs.putArrangement(projectID, RunArrangementPut(arrangement: big, ifRevision: 2, writeId: "c"), for: local) }?
            .code == BelfryErrorCode.limitReached)
        #expect(await refusal { try await runs.putArrangement(projectID, RunArrangementPut(arrangement: "{", ifRevision: 2, writeId: "c"), for: local) }?
            .code == BelfryErrorCode.invalidRequest)
        let deep = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
        #expect(await refusal { try await runs.putArrangement(projectID, RunArrangementPut(arrangement: deep, ifRevision: 2, writeId: "c"), for: local) }?
            .code == BelfryErrorCode.invalidRequest)
    }

    @Test func endChecksMembersRevisionAndEndsOnlyWhatTheCallerMay() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let book = device("book", "a", DevicePermissions.standard.union(.observeLocal))
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: book).run
        let tier = LocalTier(provider: provider, runs: runs)
        let theirs = try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id]), for: Self.batty)

        let stale = await refusal { try await runs.end(projectID, membersRevision: 1, for: book) }
        #expect(stale?.reason == RunRefusal.Reason.members && stale?.revision == 2)

        let partial = try await runs.end(projectID, membersRevision: 2, for: book)
        #expect(partial.state == .running && partial.remaining.count == 1)
        #expect(partial.results.filter { $0.outcome == RunEndResult.ended }.count == 3)
        let refused = try #require(partial.results.first { $0.outcome == RunEndResult.refused })
        #expect(refused.terminal == theirs.terminal.id && refused.error?.code == BelfryErrorCode.notPermitted)
        #expect(try await runs.status(projectID, for: book).state == .running)

        let ended = try await runs.end(projectID, membersRevision: 2, for: local)
        #expect(ended.state == .ended && ended.remaining.isEmpty)
        let status = try await runs.status(projectID, for: local)
        #expect(status.state == .ended && status.endedAt != nil && status.arrangement == nil)
        #expect(await refusal { try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id]), for: Self.batty) }?
            .reason == RunRefusal.Reason.notRunning)
        #expect(try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).started)
    }

    /// Issue 0252: every run starts at membersRevision 1, so an End meant for one run names it.
    @Test func anEndThatNamesAnotherRunEndsNothing() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let first = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        #expect(try await runs.end(projectID, membersRevision: 1, run: first.id, for: local).state == .ended)
        #expect(try await runs.end(projectID, membersRevision: 1, run: first.id, for: local).state == .ended)

        let second = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        #expect(second.id != first.id && second.membersRevision == first.membersRevision)
        let other = await refusal { try await runs.end(projectID, membersRevision: 1, run: first.id, for: local) }
        #expect(other?.code == BelfryErrorCode.conflict && other?.reason == RunRefusal.Reason.otherRun)
        #expect(try await runs.status(projectID, for: local).state == .running)
        #expect(await provider.terminals().filter { $0.state == .running }.count == 3)

        let ended = try await runs.end(projectID, membersRevision: 1, run: second.id.uppercased(), for: local)
        #expect(ended.state == .ended && ended.remaining.isEmpty)
        let third = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        #expect(try await runs.end(projectID, membersRevision: third.membersRevision, for: local).state == .ended)
    }

    @Test func runsListsEverySummaryTheCallerMaySee() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let other = UUID().uuidString
        var second = BelfryProject(id: other, name: "Other", folder: "~", tabs: [BelfryProject.Tab(title: "a")])
        second.color = "#112233"
        _ = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: device("book", "a", .standard))
        _ = try await runs.start(other, RunStartRequest(definition: RunDefinition(inline: second.json)), for: local)
        let list = await runs.list(for: local)
        #expect(list.runs.count == 2)
        let mine = try #require(list.runs.first { $0.projectId == projectID.lowercased() })
        #expect(mine.name == "Belfry" && mine.state == .running && mine.members == RunMemberCounts(total: 3, running: 3))
        #expect(mine.icon == RunIcon(symbol: "bell") && mine.arrangementRevision == 0)
        #expect(await runs.list(for: device("air", "c", .standard)).runs.count == 2)
        let watcher = device("tv", "d", [.observeOthers])
        #expect(await runs.list(for: watcher).runs.map(\.projectId) == [projectID.lowercased()])
        #expect(await runs.list(for: device("tv", "d", [])).runs.isEmpty)
        #expect(await refusal { try await runs.status(other, for: watcher) }?.code == BelfryErrorCode.notFound)
    }

    @Test func runsSurviveARestartOfTheStoreAndReadLostWhenTheirMembersAreGone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-runs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let run = try await store(provider, url: url).start(projectID, RunStartRequest(definition: inline, commandsHash: hash), for: local).run
        _ = try await store(provider, url: url).putArrangement(projectID, RunArrangementPut(arrangement: "[1]", ifRevision: 0, writeId: "w"),
                                                               for: local)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains(run.id))

        // A hand-off: the same terminals, a new store.
        let handedOff = try await store(provider, url: url).status(projectID, for: local)
        #expect(handedOff.id == run.id && handedOff.state == .running && handedOff.arrangementRevision == 1)

        // A real restart: none of them run any more; one has a record.
        let restarted = EchoProvider()
        let tests = try #require(run.slots[1].terminal)
        await restarted.setRecord(TerminalRecord(id: tests, title: "", createdAt: Date(), state: .lost, description: "Renamed"))
        let after = try store(restarted, url: url)
        let lost = try await after.status(projectID, for: local)
        #expect(lost.state == .lost && lost.slots.allSatisfy { $0.state == .lost })
        #expect(lost.arrangement == "[1]" && lost.slots[1].title == "Renamed")
        #expect(await after.list(for: local).runs.first?.state == .lost)

        // Start from the arrangement: the same slots, renamed where renamed, commands approved again.
        let notApproved = await refusal { try await after.start(projectID, RunStartRequest(from: ProjectRuns.fromArrangement), for: local) }
        #expect(notApproved?.reason == RunRefusal.Reason.commands)
        let rebuilt = try await after.start(projectID, RunStartRequest(commandsHash: hash, from: ProjectRuns.fromArrangement), for: local)
        #expect(rebuilt.started && rebuilt.run.id != run.id && rebuilt.run.state == .running)
        #expect(rebuilt.run.slots.map(\.slot) == run.slots.map(\.slot) && rebuilt.run.arrangementRevision == 1)
        #expect(rebuilt.run.slots[1].title == "Renamed")
        #expect(await restarted.typed == ["make serve\n", "swift test\n"])
        #expect(await refusal { try await after.start(projectID, RunStartRequest(from: ProjectRuns.fromArrangement), for: local) } == nil)

        // An unreadable file is set aside, never overwritten.
        try Data("{\"version\":1,\"runs\":[".utf8).write(to: url)
        let fresh = try store(restarted, url: url)
        #expect(await fresh.list(for: local).runs.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("project-runs.unreadable-") })
    }
}

#if os(macOS)
@testable import BelfryClient

@Suite(.timeLimit(.minutes(1))) struct ProjectRunEndToEndTests {
    @Test func overMutualTLSPermissionsFollowControlOthers() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        let projectID = UUID().uuidString
        let tab = BelfryProject.Tab(title: "Server", command: "make serve")
        let project = BelfryProject(id: projectID, name: "Belfry", folder: "~", tabs: [tab, BelfryProject.Tab(title: "Shell")])
        try await LoopbackServer.with(pairedClients: [book, air], runs: true) { server in
            #expect(try await server.client(book).info().capabilities?.contains(ServerCapability.projectsRuns) == true)
            #expect(try await server.client(book).info().offers(ServerCapability.projectsRunsAdoptOnly))
            #expect(try await server.client(book).info().offers(ServerCapability.projectsRunsStartOnce))
            #expect(try await server.client(book).info().offers(ServerCapability.projectsRunsEndNamesRun))
            #expect(try await server.client(book).info().offers(ServerCapability.projectsRunsRestartOnce))
            #expect(try await server.client(book).info().offers(ServerCapability.projectsRunsRestartReplaces))
            #expect(try await server.client(book).info().offers(ServerCapability.projectsRunsRestartSize))
            let bookClient = server.client(book), airClient = server.client(air)
            let request = RunStartRequest(definition: RunDefinition(inline: project.json), commandsHash: ProjectRuns.commandsHash(for: project))
            let started = try await bookClient.startRun(projectID, request)
            #expect(started.started && started.run.slots.count == 2)
            #expect(try await airClient.startRun(projectID, request).started == false)
            #expect(await server.provider.typed == ["make serve\n"])

            // air sees it (controlOwn) but may control none of book's terminals.
            #expect(try await airClient.runs().runs.map(\.projectId) == [projectID.lowercased()])
            let put = RunArrangementPut(arrangement: "{}", ifRevision: 0, writeId: "air1")
            await #expect(throws: RunRefusal.self) { try await airClient.putRunArrangement(projectID, put) }
            let partial = try await airClient.endRun(projectID, membersRevision: 1)
            #expect(partial.state == .running && partial.remaining.count == 2)
            let stale = await #expect(throws: RunRefusal.self) { try await airClient.endRun(projectID, membersRevision: 9) }
            #expect(stale?.reason == RunRefusal.Reason.members && stale?.revision == 1)
            #expect(try await bookClient.putRunArrangement(projectID, put).arrangementRevision == 1)

            try server.server.setPermissions(DevicePermissions.standard.union(.controlOthers), for: air.pin)
            #expect(try await airClient.putRunArrangement(projectID, RunArrangementPut(arrangement: "[]", ifRevision: 1, writeId: "air2"))
                .arrangementRevision == 2)
            let status = try await airClient.run(projectID)
            #expect(status.arrangement == "[]" && status.slots.allSatisfy { $0.visible })
            let other = await #expect(throws: RunRefusal.self) {
                try await airClient.endRun(projectID, membersRevision: status.membersRevision, run: UUID().uuidString.lowercased())
            }
            #expect(other?.code == BelfryErrorCode.conflict && other?.reason == RunRefusal.Reason.otherRun)
            #expect(try await airClient.run(projectID).state == .running)
            await #expect(throws: (any Error).self) { try await airClient.endRun(projectID, membersRevision: status.membersRevision, run: "") }
            #expect(try await airClient.run(projectID).state == .running)
            let ended = try await airClient.endRun(projectID, membersRevision: status.membersRevision, run: status.id)
            #expect(ended.state == .ended && ended.results.allSatisfy { $0.outcome == RunEndResult.ended })
            await #expect(throws: BelfryClientError.self) { try await server.client(book).run("not a uuid?") }
        }
    }
}
#endif

@Suite(.timeLimit(.minutes(1))) struct ProjectRunLocalSocketTests {
    @Test func theLocalRoutesWorkOverARealSocket() async throws {
        let provider = EchoProvider()
        let runs = try RunStore(url: nil, provider: provider, limiter: TerminalLimiter())
        let server = try await LocalSocketServer.start(provider: provider, runs: runs)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let projectID = UUID().uuidString
        let tab = BelfryProject.Tab(title: "Server", command: "make serve")
        let project = BelfryProject(id: projectID, name: "Belfry", folder: "~", tabs: [tab])

        #expect(try await client.serverInfo().offers(ServerCapability.projectsRunsAdoptOnly))
        #expect(try await client.serverInfo().offers(ServerCapability.projectsRunsStartOnce))
        #expect(try await client.serverInfo().offers(ServerCapability.projectsRunsEndNamesRun))
        #expect(try await client.serverInfo().offers(ServerCapability.projectsRunsRestartOnce))
        #expect(try await client.serverInfo().offers(ServerCapability.projectsRunsRestartReplaces))
        #expect(try await client.serverInfo().offers(ServerCapability.projectsRunsRestartSize))
        let missing = await #expect(throws: RunRefusal.self) { try await client.run(projectID) }
        #expect(missing?.code == BelfryErrorCode.notFound)
        let nothing = await #expect(throws: RunRefusal.self) {
            try await client.startRun(projectID, RunStartRequest(definition: RunDefinition(inline: project.json),
                                                                 commandsHash: ProjectRuns.commandsHash(for: project), adoptOnly: true))
        }
        #expect(nothing?.code == BelfryErrorCode.conflict && nothing?.reason == RunRefusal.Reason.nothingToAdopt)
        #expect(await provider.terminals().isEmpty)
        let unapproved = await #expect(throws: RunRefusal.self) {
            try await client.startRun(projectID, RunStartRequest(definition: RunDefinition(inline: project.json)))
        }
        #expect(unapproved?.reason == RunRefusal.Reason.commands)
        let started = try await client.startRun(projectID, RunStartRequest(definition: RunDefinition(inline: project.json),
                                                                            commandsHash: ProjectRuns.commandsHash(for: project)))
        #expect(started.started && started.run.startedBy == .local("batty"))
        #expect(try await client.runs().runs.first?.members.running == 1)
        let member = try await client.createBatch(BatchCreateTerminalsRequest(terminals: [
            CreateTerminalRequest(labels: [ProjectRuns.runLabel: started.run.id], purpose: .interactive)]))
        #expect(member.created.count == 1)
        var status = try await client.run(projectID)
        #expect(status.slots.count == 2 && status.membersRevision == 2)
        let arranged = try await client.putRunArrangement(projectID, RunArrangementPut(arrangement: "{}", ifRevision: 0, writeId: "w"))
        #expect(arranged.arrangementRevision == 1)
        let ended0 = try #require(started.run.slots[0].terminal)
        try await client.terminate(ended0)
        let restart = RunRestartRequest(commands: false, requestID: UUID().uuidString, replaces: ended0, columns: 132, rows: 43)
        status = try await client.restartRunSlot(projectID, slot: tab.id, restart)
        #expect(status.slots[0].state == .running && status.membersRevision == 3 && status.slots[0].folder == "~")
        let restarted = try #require(await provider.terminals().first { $0.id == status.slots[0].terminal })
        #expect(restarted.columns == 132 && restarted.rows == 43)
        #expect(try await client.restartRunSlot(projectID, slot: tab.id, restart) == status)
        let moved = await #expect(throws: RunRefusal.self) {
            try await client.restartRunSlot(projectID, slot: tab.id, RunRestartRequest(commands: false, replaces: ended0))
        }
        #expect(moved?.code == BelfryErrorCode.conflict && moved?.reason == RunRefusal.Reason.slotMoved)
        let other = try await provider.create(CreateTerminalRequest(labels: [ProjectRuns.legacyProjectLabel: projectID]), for: .local("batty"))
        status = try await client.addRunMembers(projectID, terminals: [other.terminal.id])
        #expect(status.slots.count == 3)
        try await client.terminate(other.terminal.id)
        status = try await client.removeRunSlot(projectID, slot: try #require(status.slots.last?.slot))
        #expect(status.slots.count == 2)
        let otherRun = await #expect(throws: RunRefusal.self) {
            try await client.endRun(projectID, membersRevision: status.membersRevision, run: UUID().uuidString.lowercased())
        }
        #expect(otherRun?.code == BelfryErrorCode.conflict && otherRun?.reason == RunRefusal.Reason.otherRun)
        let ended = try await client.endRun(projectID, membersRevision: status.membersRevision, run: started.run.id)
        #expect(ended.state == .ended)
        #expect(await provider.typed == ["make serve\n"])
        try await server.stop()
        await #expect(throws: (any Error).self) { try await client.runs() }
    }

    @Test func aServerWithoutRunsAnswersUnsupported() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider())
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        await #expect(throws: LocalTierError.unsupported(ServerCapability.projectsRuns)) { try await client.runs() }
        try await server.stop()
    }
}
