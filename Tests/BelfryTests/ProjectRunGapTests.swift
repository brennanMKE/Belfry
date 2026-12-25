// ProjectRunGapTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Holds the first call at an armed point until the test opens it, so a test can run another
/// request while a store method is suspended there.
actor ProviderGate {
    enum Point { case terminals, records, terminate, create }

    private var armed: Point?
    private var arrived = false
    private var held: CheckedContinuation<Void, Never>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func arm(_ point: Point) {
        armed = point
        arrived = false
    }

    func pass(_ point: Point) async {
        guard armed == point else { return }
        armed = nil
        arrived = true
        for waiter in arrivals { waiter.resume() }
        arrivals = []
        await withCheckedContinuation { held = $0 }
    }

    func arrival() async {
        if arrived { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func open() {
        held?.resume()
        held = nil
    }
}

/// An `EchoProvider` whose `terminals()`, `terminalRecords(_:)`, `create` and `terminate` can be held by a `ProviderGate`.
struct GatedProvider: PTYProvider {
    let inner: EchoProvider
    let gate: ProviderGate

    func terminals() async -> [TerminalInfo] {
        await gate.pass(.terminals)
        return await inner.terminals()
    }

    func terminalRecords(_ ids: [String]) async -> [String: TerminalRecord] {
        await gate.pass(.records)
        return await inner.terminalRecords(ids)
    }

    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        await gate.pass(.create)
        return try await inner.create(request, for: client)
    }

    func terminate(_ id: String, by client: ClientIdentity) async throws {
        await gate.pass(.terminate)
        try await inner.terminate(id, by: client)
    }
    func forget(_ id: String, by client: ClientIdentity) async throws { try await inner.forget(id, by: client) }

    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        try await inner.attach(id, role: role, for: client)
    }

    func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws { try await inner.annotate(id, annotation) }
    func secrets(for id: String) async -> ProcessSecrets? { await inner.secrets(for: id) }
    var typesInput: Bool { inner.typesInput }
}

/// Issue 0196: gaps in running Projects that Batty found.
@Suite(.timeLimit(.minutes(1))) struct ProjectRunGapTests {
    static let batty = ClientIdentity.local("batty")
    let local = RunCaller.local(ProjectRunGapTests.batty)
    let projectID = UUID().uuidString
    let tabs = [BelfryProject.Tab(title: "Server", folder: "srv", command: "make serve"),
                BelfryProject.Tab(title: "Tests", command: "swift test"),
                BelfryProject.Tab(title: "Shell")]

    var project: BelfryProject { BelfryProject(id: projectID, name: "Belfry", folder: "/tmp/belfry", tabs: tabs) }
    var inline: RunDefinition { RunDefinition(inline: project.json) }
    var hash: String { ProjectRuns.commandsHash(for: project) }

    func store(_ provider: any PTYProvider, url: URL? = nil) throws -> RunStore {
        try RunStore(url: url, provider: provider, limiter: TerminalLimiter())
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

    func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-runs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    // MARK: - 1. Project ids in any case

    @Test func anIdInEitherCaseIsOneRun() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let upper = projectID.uppercased(), lower = projectID.lowercased()
        let first = try await runs.start(upper, RunStartRequest(definition: inline, commandsHash: hash), for: local)
        #expect(first.started && first.run.projectId == lower)
        let again = try await runs.start(lower, RunStartRequest(definition: inline, commandsHash: hash), for: local)
        #expect(!again.started && again.run.id == first.run.id)
        #expect(await provider.typed == ["make serve\n", "swift test\n"])
        #expect(try await runs.status(upper, for: local).id == first.run.id)
        #expect(await runs.list(for: local).runs.map(\.projectId) == [lower])
        let labels = await provider.terminals().map { $0.labels[ProjectRuns.projectLabel] }
        #expect(labels.allSatisfy { $0 == lower })
        #expect(await refusal { try await runs.status("not-a-uuid", for: local) }?.code == BelfryErrorCode.invalidRequest)
    }

    @Test func labelsInEitherCaseMarkTheProject() async throws {
        #expect(ProjectRuns.isLabelled([ProjectRuns.legacyProjectLabel: projectID.lowercased()], for: projectID.uppercased()))
        #expect(ProjectRuns.isLabelled([ProjectRuns.projectLabel: projectID.uppercased()], for: projectID.lowercased()))
        #expect(!ProjectRuns.isLabelled([ProjectRuns.projectLabel: UUID().uuidString], for: projectID))

        let provider = EchoProvider()
        let older = try await provider.create(CreateTerminalRequest(labels: [ProjectRuns.legacyProjectLabel: projectID.lowercased()]),
                                              for: Self.batty)
        let runs = try store(provider)
        let refused = await refusal { try await runs.start(projectID.uppercased(), RunStartRequest(definition: inline, commandsHash: hash), for: local) }
        #expect(refused?.reason == RunRefusal.Reason.running && refused?.terminals == [older.terminal.id])
        #expect(await provider.typed.isEmpty)
    }

    @Test func aStoredUppercaseIdLoadsAsTheLowercaseOne() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let run = try await store(provider, url: url).start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let text = try String(contentsOf: url, encoding: .utf8)
        try text.replacingOccurrences(of: projectID.lowercased(), with: projectID.uppercased()).write(to: url, atomically: true, encoding: .utf8)
        let reloaded = try store(provider, url: url)
        let again = try await reloaded.start(projectID.lowercased(), RunStartRequest(definition: inline, commands: false), for: local)
        #expect(!again.started && again.run.id == run.id && again.run.projectId == projectID.lowercased())
        #expect(await provider.terminals().count == 3)
    }

    // MARK: - 2. Commands for approval

    @Test func slotsCarryTheirCommandsForCallersWithControlOwn() async throws {
        let runs = try store(EchoProvider())
        _ = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        let status = try await runs.status(projectID, for: local)
        #expect(status.slots.map(\.command) == ["make serve", "swift test", nil])
        let air = RunCaller.device(Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "c", count: 64)), name: "air",
                                                               pairedAt: Date(), permissions: .standard)))
        let hidden = try await runs.status(projectID, for: air)
        #expect(hidden.slots.allSatisfy { !$0.visible } && hidden.slots.map(\.command) == ["make serve", "swift test", nil])
        let watcher = RunCaller.device(Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "d", count: 64)), name: "tv",
                                                                   pairedAt: Date(), permissions: [.observeOthers, .observeLocal])))
        #expect(try await runs.status(projectID, for: watcher).slots.allSatisfy { $0.command == nil })
        let restartHash = ProjectRuns.commandsHash([(status.slots[0].slot, try #require(status.slots[0].command))])
        #expect(restartHash == ProjectRuns.commandsHash([(tabs[0].id, "make serve")]))
    }

    // MARK: - 3. Labels and tags at start

    @Test func aStartPutsItsLabelsAndTagsOnEveryTerminalAndRestart() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let request = RunStartRequest(definition: inline, commands: false,
                                      labels: [ProjectRuns.legacyProjectLabel: projectID.lowercased()],
                                      slotLabels: [tabs[0].id: [ProjectRuns.legacySlotLabel: "0.1"]], tags: ["project"])
        let run = try await runs.start(projectID, request, for: local).run
        let serverID = try #require(run.slots[0].terminal), shellID = try #require(run.slots[2].terminal)
        let server = try #require(await provider.info(serverID))
        #expect(server.labels[ProjectRuns.legacyProjectLabel] == projectID.lowercased() && server.labels[ProjectRuns.legacySlotLabel] == "0.1")
        #expect(server.labels[ProjectRuns.runLabel] == run.id && server.tags == ["project"])
        let shell = try #require(await provider.info(shellID))
        #expect(shell.labels[ProjectRuns.legacySlotLabel] == nil && shell.labels[ProjectRuns.legacyProjectLabel] != nil && shell.tags == ["project"])

        try await provider.terminate(server.id, by: Self.batty)
        let restarted = try await runs.restart(projectID, slot: tabs[0].id, RunRestartRequest(commands: false), for: local)
        let againID = try #require(restarted.slots[0].terminal)
        let again = try #require(await provider.info(againID))
        #expect(again.id != server.id && again.labels[ProjectRuns.legacySlotLabel] == "0.1" && again.tags == ["project"])
    }

    @Test func aStartsLabelsCantBeTheServersOrInvalid() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let bad: [RunStartRequest] = [
            RunStartRequest(definition: inline, commands: false, labels: [ProjectRuns.runLabel: "x"]),
            RunStartRequest(definition: inline, commands: false, slotLabels: [tabs[0].id: [ProjectRuns.projectLabel: UUID().uuidString]]),
            RunStartRequest(definition: inline, commands: false, labels: ["Not Valid": "x"]),
            RunStartRequest(definition: inline, commands: false, slotLabels: ["nope": ["a": "b"]]),
            RunStartRequest(definition: inline, commands: false, tags: ["NOPE"]),
            RunStartRequest(definition: inline, commands: false,
                            labels: Dictionary(uniqueKeysWithValues: (0..<30).map { ("k\($0)", "v") })),
        ]
        for request in bad {
            let refused = await refusal { try await runs.start(projectID, request, for: local) }
            #expect(refused?.code == BelfryErrorCode.invalidRequest)
        }
        #expect(await provider.terminals().isEmpty)
    }

    // MARK: - 4. Ended, not lost

    @Test func aMemberThatEndedAndWasForgottenReadsExitedNotLost() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let ids = run.slots.compactMap(\.terminal)
        try await provider.terminate(ids[0], by: Self.batty)
        try await provider.forget(ids[0], by: Self.batty)
        var status = try await runs.status(projectID, for: local)
        #expect(status.state == .running && status.slots[0].state == .exited)
        for id in ids.dropFirst() {
            try await provider.terminate(id, by: Self.batty)
            try await provider.forget(id, by: Self.batty)
        }
        status = try await runs.status(projectID, for: local)
        #expect(status.state == .ended && status.slots.allSatisfy { $0.state == .exited })
        #expect(await runs.list(for: local).runs.first?.members == RunMemberCounts(total: 3, exited: 3))
        #expect(try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).started)
    }

    @Test func anExitSeenBeforeARestartIsKeptAndTheRestAreLost() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let runs = try store(provider, url: url)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let tests = try #require(run.slots[1].terminal)
        await provider.update(tests) { $0.state = .exited(code: 3) }
        #expect(try await runs.status(projectID, for: local).slots[1].exitCode == 3)

        let after = try store(EchoProvider(), url: url)
        let status = try await after.status(projectID, for: local)
        #expect(status.slots.map(\.state) == [.lost, .exited, .lost] && status.slots[1].exitCode == 3)
        #expect(status.state == .lost)
    }

    // MARK: - 5. No lost updates

    @Test func anArrangementWrittenWhileMembersJoinIsKept() async throws {
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate))
        _ = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        let older = try await inner.create(CreateTerminalRequest(labels: [ProjectRuns.legacyProjectLabel: projectID]), for: Self.batty)
        await gate.arm(.terminals)
        let adding = Task { try await runs.addMembers(projectID, RunMembersRequest(terminals: [older.terminal.id]), for: local) }
        await gate.arrival()
        let put = try await runs.putArrangement(projectID, RunArrangementPut(arrangement: "[1]", ifRevision: 0, writeId: "w1"), for: local)
        #expect(put.arrangementRevision == 1)
        await gate.open()
        _ = try await adding.value
        let status = try await runs.status(projectID, for: local)
        #expect(status.arrangement == "[1]" && status.arrangementRevision == 1)
        #expect(status.slots.count == 4 && status.membersRevision == 2)
    }

    @Test func aTerminalThatJoinsWhileASlotIsRemovedStays() async throws {
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate))
        let tier = LocalTier(provider: inner, runs: runs)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        try await inner.terminate(try #require(run.slots[2].terminal), by: Self.batty)
        await gate.arm(.terminals)
        let removing = Task { try await runs.removeSlot(projectID, slot: tabs[2].id, for: local) }
        await gate.arrival()
        let joined = try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id], purpose: .interactive), for: Self.batty)
        await gate.open()
        _ = try await removing.value
        let status = try await runs.status(projectID, for: local)
        #expect(status.slots.map(\.slot).prefix(2) == [tabs[0].id, tabs[1].id] && !status.slots.contains { $0.slot == tabs[2].id })
        #expect(status.slots.contains { $0.terminal == joined.terminal.id } && status.membersRevision == 3)
    }

    @Test func anEndSeesAMemberThatJoinedWhileItRead() async throws {
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate))
        let tier = LocalTier(provider: inner, runs: runs)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        await gate.arm(.terminals)
        let ending = Task { try await runs.end(projectID, membersRevision: 1, for: local) }
        await gate.arrival()
        let joined = try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id], purpose: .interactive), for: Self.batty)
        await gate.open()
        let refused = await refusal { try await ending.value }
        #expect(refused?.reason == RunRefusal.Reason.members && refused?.revision == 2)
        let status = try await runs.status(projectID, for: local)
        #expect(status.state == .running && status.slots.contains { $0.terminal == joined.terminal.id && $0.state == .running })
    }

    @Test func anArrangementWrittenWhileALostRunIsRebuiltIsCarried() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        _ = try await store(EchoProvider(), url: url).start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate), url: url)
        #expect(try await runs.status(projectID, for: local).state == .lost)
        await gate.arm(.records)
        let rebuilding = Task { try await runs.start(projectID, RunStartRequest(commands: false, from: ProjectRuns.fromArrangement), for: local) }
        await gate.arrival()
        _ = try await runs.putArrangement(projectID, RunArrangementPut(arrangement: "[2]", ifRevision: 0, writeId: "w"), for: local)
        await gate.open()
        let rebuilt = try await rebuilding.value
        #expect(rebuilt.started && rebuilt.run.arrangement == "[2]" && rebuilt.run.arrangementRevision == 1)
    }

    // MARK: - 6. A leftover ending

    func leaveEnding(_ url: URL) throws {
        var file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var stored = try #require(file["runs"] as? [[String: Any]])
        stored[0]["phase"] = "ending"
        file["runs"] = stored
        try JSONSerialization.data(withJSONObject: file).write(to: url)
    }

    @Test func aLeftoverEndingIsRunningWhenAMemberRuns() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let run = try await store(provider, url: url).start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        try leaveEnding(url)
        let runs = try store(provider, url: url)
        let again = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        #expect(!again.started && again.run.id == run.id && again.run.state == .running)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("ending") == false)
        #expect(try await runs.end(projectID, membersRevision: 1, for: local).state == .ended)
    }

    @Test func aLeftoverEndingIsEndedWhenNoMemberRuns() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let run = try await store(provider, url: url).start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        for id in run.slots.compactMap(\.terminal) { try await provider.terminate(id, by: Self.batty) }
        try leaveEnding(url)
        let runs = try store(provider, url: url)
        let status = try await runs.status(projectID, for: local)
        #expect(status.state == .ended && status.endedAt != nil)
        #expect(try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).started)
    }

    // MARK: - Wanted

    @Test func theListSaysWhoIsAttached() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        var summary = try #require(await runs.list(for: local).runs.first)
        #expect(summary.connected == [])
        let member = try #require(run.slots[1].terminal)
        let attachment = try await provider.attach(member, role: .controller, for: Self.batty)
        summary = try #require(await runs.list(for: local).runs.first)
        #expect(summary.connected?.map(\.slots) == [[tabs[1].id]] && summary.lastConnectedAt == nil)
        _ = attachment
    }

    @Test func aStartMayCarryTheArrangement() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let invalid = await refusal {
            try await runs.start(projectID, RunStartRequest(definition: inline, commands: false, arrangement: "{"), for: local)
        }
        let none = await provider.terminals().isEmpty
        #expect(invalid?.code == BelfryErrorCode.invalidRequest && none)
        let started = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false, arrangement: "{\"a\":1}"), for: local)
        #expect(started.run.arrangement == "{\"a\":1}" && started.run.arrangementRevision == 1)
        let again = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false, arrangement: "[]"), for: local)
        #expect(!again.started && again.run.arrangement == "{\"a\":1}")
    }

    @Test func aProjectWithNoTabsIsABadRequest() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let empty = BelfryProject(id: projectID, name: "Views", folder: "~", tabs: [])
        let refused = await refusal { try await runs.start(projectID, RunStartRequest(definition: RunDefinition(inline: empty.json)), for: local) }
        #expect(refused?.code == BelfryErrorCode.invalidRequest && refused?.error.contains("no Tabs") == true)
        #expect(await refusal { try await runs.status(projectID, for: local) }?.code == BelfryErrorCode.notFound)
    }

    @Test func atTheLimitARunThatEndedByItselfMakesRoom() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let snapshot = StoredSnapshot(BelfryProject(id: UUID().uuidString, name: "Old", folder: "~", tabs: [BelfryProject.Tab()]), revision: nil)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        var stored: [StoredRun] = []
        var oldestEnded = ""
        for index in 0..<ProjectRuns.maxRuns {
            let id = UUID().uuidString.lowercased()
            var slot = StoredSlot(slot: "s", terminal: "gone\(index)")
            if index % 2 == 1 {
                slot.exited = true
                if oldestEnded.isEmpty { oldestEnded = id }
            }
            stored.append(StoredRun(id: UUID().uuidString.lowercased(), projectId: id, snapshot: snapshot, slots: [slot], membersRevision: 1,
                                    startedAt: base.addingTimeInterval(Double(index)), startedBy: .local("batty")))
        }
        try BelfryJSON.encoder().encode(StoredRuns(version: 1, runs: stored)).write(to: url)
        let runs = try store(EchoProvider(), url: url)
        let started = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local)
        #expect(started.started)
        let kept = await runs.list(for: local).runs
        #expect(kept.count == ProjectRuns.maxRuns && !kept.contains { $0.projectId == oldestEnded })
        #expect(kept.contains { $0.projectId == stored[0].projectId })
    }
}
