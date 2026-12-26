// RunStartOnceTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// A wall clock tests move by hand.
private final class StartClock: Sendable {
    private let current: Mutex<Date>
    init(_ start: Date = Date(timeIntervalSinceReferenceDate: 0)) { current = Mutex(start) }
    var now: @Sendable () -> Date { { [self] in current.withLock { $0 } } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 += seconds } }
}

/// Issue 0239: a run start with a `requestID` is safe to repeat.
@Suite(.timeLimit(.minutes(1))) struct RunStartOnceTests {
    static let batty = ClientIdentity.local("batty")
    let local = RunCaller.local(RunStartOnceTests.batty)
    let projectID = UUID().uuidString
    let tabs = [BelfryProject.Tab(title: "Server", command: "make serve"),
                BelfryProject.Tab(title: "Tests", command: "swift test"),
                BelfryProject.Tab(title: "Shell")]

    var project: BelfryProject { BelfryProject(id: projectID, name: "Belfry", folder: "/tmp/belfry", tabs: tabs) }
    var hash: String { ProjectRuns.commandsHash(for: project) }

    func request(_ id: String?) -> RunStartRequest {
        RunStartRequest(definition: RunDefinition(inline: project.json), commandsHash: hash, requestID: id)
    }

    func store(_ provider: any PTYProvider, url: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) throws -> RunStore {
        try RunStore(url: url, provider: provider, limiter: TerminalLimiter(), now: now)
    }

    /// The answer as the wire carries it (dates in whole seconds), as a restart reads it back.
    func wire(_ response: RunStartResponse) throws -> RunStartResponse {
        try BelfryJSON.decoder().decode(RunStartResponse.self, from: try BelfryJSON.encoder().encode(response))
    }

    /// The answer as a restart reads it back from the file: no terminal, so no secrets, and no
    /// arrangement or commands.
    func fromDisk(_ response: RunStartResponse) throws -> RunStartResponse {
        var response = try wire(response)
        response.results = response.results.map { RunSlotResult(slot: $0.slot, status: $0.status, error: $0.error) }
        response.run.arrangement = nil
        for index in response.run.slots.indices { response.run.slots[index].command = nil }
        return response
    }

    func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-starts-\(UUID().uuidString)")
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

    @Test func aRepeatAnswersTheFirstStartAndTypesNothing() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let first = try await runs.start(projectID, request("s1"), for: local)
        #expect(first.started && first.results.map(\.status) == [201, 201, 201])
        let again = try await runs.start(projectID, request("s1"), for: local)
        #expect(again == first)
        #expect(await provider.typed == ["make serve\n", "swift test\n"])
        #expect(await provider.terminals().count == 3)
        // Without an id a start is answered as before: the live run, nothing started.
        let plain = try await runs.start(projectID, request(nil), for: local)
        #expect(!plain.started && plain.run.id == first.run.id)
    }

    @Test func aRepeatAfterTheRunEndedStillAnswersTheFirstStart() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let first = try await runs.start(projectID, request("s1"), for: local)
        _ = try await runs.end(projectID, membersRevision: 1, for: local)
        #expect(try await runs.status(projectID, for: local).state == .ended)
        let again = try await runs.start(projectID, request("s1"), for: local)
        #expect(again == first)
        #expect(await provider.typed.count == 2)
        #expect(await provider.terminals().filter { $0.state == .running }.isEmpty)
        // A new id starts the Project again.
        let next = try await runs.start(projectID, request("s2"), for: local)
        #expect(next.started && next.run.id != first.run.id)
        #expect(await provider.typed.count == 4)
    }

    @Test func anotherCallersSameIdIsItsOwnStart() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let first = try await runs.start(projectID, request("s1"), for: local)
        _ = try await runs.end(projectID, membersRevision: 1, for: local)
        let other = RunCaller.local(ClientIdentity.local("other"))
        let theirs = try await runs.start(projectID, request("s1"), for: other)
        #expect(theirs.started && theirs.run.id != first.run.id)
        #expect(await provider.typed.count == 4)
        #expect(try await runs.start(projectID, request("s1"), for: local) == first)
        #expect(try await runs.start(projectID, request("s1"), for: other) == theirs)
    }

    @Test(arguments: ["", "has space", String(repeating: "a", count: 129), "tab\there", "é"])
    func anInvalidIdIsRefused(_ id: String) async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let refused = await refusal { try await runs.start(projectID, request(id), for: local) }
        #expect(refused?.status == 400 && refused?.body.code == BelfryErrorCode.invalidRequest)
        #expect(await provider.terminals().isEmpty)
    }

    @Test func aStartRefusedBeforeCreatingIsForgotten() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        var unapproved = request("s1")
        unapproved.commandsHash = nil
        let refused = await refusal { try await runs.start(projectID, unapproved, for: local) }
        #expect(refused?.body.reason == RunRefusal.Reason.commands)
        let started = try await runs.start(projectID, request("s1"), for: local)
        #expect(started.started)
        #expect(await provider.typed.count == 2)
    }

    @Test func aConcurrentRepeatWaitsForTheFirst() async throws {
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate))
        await gate.arm(.create)
        let first = Task { try await runs.start(projectID, request("s1"), for: local) }
        await gate.arrival()
        let (repeated, signal) = AsyncStream<Void>.makeStream()
        await runs.setOnStartRepeat { signal.yield() }
        let second = Task { try await runs.start(projectID, request("s1"), for: local) }
        var waiting = repeated.makeAsyncIterator()
        _ = await waiting.next()
        await gate.open()
        let a = try await first.value, b = try await second.value
        #expect(a == b && a.started)
        #expect(await inner.typed == ["make serve\n", "swift test\n"])
        #expect(await inner.terminals().count == 3)
    }

    @Test func aStartThatCouldNotStoreItsRunKeepsItsFailure() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        await runs.setFailsSaves(true)
        let failed = await refusal { try await runs.start(projectID, request("s1"), for: local) }
        #expect(failed?.status == 500)
        #expect(await provider.typed.count == 2)
        await runs.setFailsSaves(false)
        let again = await refusal { try await runs.start(projectID, request("s1"), for: local) }
        #expect(again?.status == 500 && again?.body == failed?.body)
        #expect(await provider.typed.count == 2)
        #expect(await provider.terminals().count == 3)
    }

    // MARK: - Restart

    @Test func theAnswerOutlastsARestart() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let first = try await store(EchoProvider(), url: url).start(projectID, request("s1"), for: local)
        let starts = folder.appending(path: RunStore.startsFileName)
        let mode = try FileManager.default.attributesOfItem(atPath: starts.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let fresh = EchoProvider()
        let restarted = try store(fresh, url: url)
        let repeated = try await restarted.start(projectID, request("s1"), for: local)
        #expect(try repeated == fromDisk(first))
        #expect(repeated.results.count == first.results.count && repeated.results.allSatisfy { $0.terminal == nil && $0.status == 201 })
        #expect(await fresh.typed.isEmpty)
        #expect(await fresh.terminals().isEmpty)
    }

    @Test func theStartsFileHoldsNoSecrets() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let runs = try store(EchoProvider(), url: url)
        let first = try await runs.start(projectID, request("s1"), for: local)
        let secrets = first.results.compactMap(\.terminal?.secrets).flatMap { [$0.control.value, $0.status.value] }
        #expect(secrets.count == 6)
        let text = try String(contentsOf: folder.appending(path: RunStore.startsFileName), encoding: .utf8)
        #expect(!text.contains("secrets"))
        for secret in secrets { #expect(!text.contains(secret)) }
        // In memory the repeat still carries them.
        #expect(try await runs.start(projectID, request("s1"), for: local) == first)
    }

    /// Commands may hold secrets, and the arrangement is the client's: neither is written.
    @Test func theStartsFileHoldsNoCommandsOrArrangement() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let arrangement = #"{"layout":"arrangement-marker"}"#
        var withArrangement = request("s1")
        withArrangement.arrangement = arrangement
        let runs = try store(EchoProvider(), url: url)
        let first = try await runs.start(projectID, withArrangement, for: local)
        #expect(first.run.arrangement == arrangement && first.run.slots.map(\.command) == ["make serve", "swift test", nil])
        let text = try String(contentsOf: folder.appending(path: RunStore.startsFileName), encoding: .utf8)
        #expect(!text.contains("make serve") && !text.contains("swift test") && !text.contains("arrangement-marker"))
        #expect(try await runs.start(projectID, withArrangement, for: local) == first)

        let fresh = EchoProvider()
        let repeated = try await store(fresh, url: url).start(projectID, withArrangement, for: local)
        #expect(try repeated == fromDisk(first))
        #expect(repeated.run.arrangement == nil && repeated.run.slots.allSatisfy { $0.command == nil })
        #expect(await fresh.typed.isEmpty)
    }

    @Test func anEndDropsExpiredStartsFromTheFile() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let clock = StartClock()
        let runs = try store(EchoProvider(), url: url, now: clock.now)
        let first = try await runs.start(projectID, request("s1"), for: local)
        let starts = folder.appending(path: RunStore.startsFileName)
        func remembered() throws -> [String] {
            let data = try #require(try PrivateFile.read(starts))
            return try BelfryJSON.decoder().decode(StoredRunStarts.self, from: data).starts.map(\.requestID)
        }
        #expect(try remembered() == ["s1"])
        clock.advance(CreateRequestID.window)
        _ = try await runs.end(projectID, membersRevision: first.run.membersRevision, for: local)
        #expect(try remembered().isEmpty)
    }

    @Test func loadingDropsExpiredStartsFromTheFile() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let clock = StartClock()
        _ = try await store(EchoProvider(), url: url, now: clock.now).start(projectID, request("s1"), for: local)
        clock.advance(CreateRequestID.window - 60)
        _ = try await store(EchoProvider(), url: url, now: clock.now).start(projectID, request("s2"), for: local)
        clock.advance(60)
        _ = try store(EchoProvider(), url: url, now: clock.now)
        let data = try #require(try PrivateFile.read(folder.appending(path: RunStore.startsFileName)))
        let file = try BelfryJSON.decoder().decode(StoredRunStarts.self, from: data)
        #expect(file.starts.map(\.requestID) == ["s2"])
    }

    @Test func loadingStripsSecretsAnOlderFileKept() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let first = try await store(EchoProvider(), url: url).start(projectID, request(nil), for: local)
        let secret = try #require(first.results.first?.terminal?.secrets.control.value)
        let old = RememberedRunStart(caller: CreateOnce.callerKey(Self.batty), requestID: "s1", age: 1, projectId: projectID.lowercased(),
                                     runID: first.run.id, response: first)
        let starts = folder.appending(path: RunStore.startsFileName)
        try PrivateFile.write(try BelfryJSON.encoder().encode(StoredRunStarts(version: 1, savedAt: Date(), starts: [old])), to: starts)
        #expect(try String(contentsOf: starts, encoding: .utf8).contains(secret))
        #expect(try String(contentsOf: starts, encoding: .utf8).contains("make serve"))
        _ = try store(EchoProvider(), url: url)
        #expect(try !String(contentsOf: starts, encoding: .utf8).contains(secret))
        #expect(try !String(contentsOf: starts, encoding: .utf8).contains("make serve"))
    }

    @Test func aStartCutOffWhileCreatingIsRefusedAfterARestart() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try store(GatedProvider(inner: inner, gate: gate), url: url)
        await gate.arm(.create)
        let first = Task { try await runs.start(projectID, request("s1"), for: local) }
        await gate.arrival()

        // The server stopped here: the pending entry is on disk, the run isn't.
        let fresh = EchoProvider()
        let restarted = try store(fresh, url: url)
        let refused = await refusal { try await restarted.start(projectID, request("s1"), for: local) }
        #expect(refused?.status == 409 && refused?.body.reason == RunRefusal.Reason.interrupted)
        #expect(await fresh.typed.isEmpty)
        #expect(await fresh.terminals().isEmpty)
        // A new id is a new start.
        #expect(try await restarted.start(projectID, request("s2"), for: local).started)

        await gate.open()
        _ = try await first.value
    }

    @Test func aStartCutOffAfterStoringItsRunAnswersThatRunAfterARestart() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let provider = EchoProvider()
        let run = try await store(provider, url: url).start(projectID, request(nil), for: local).run
        let caller = CreateOnce.callerKey(Self.batty)
        let pending = RememberedRunStart(caller: caller, requestID: "s1", age: 1, projectId: projectID.lowercased(), runID: run.id)
        let file = StoredRunStarts(version: 1, savedAt: Date(), starts: [pending])
        try PrivateFile.write(try BelfryJSON.encoder().encode(file), to: folder.appending(path: RunStore.startsFileName))

        let restarted = try store(provider, url: url)
        let answered = try await restarted.start(projectID, request("s1"), for: local)
        #expect(answered.started && answered.run.id == run.id && answered.results.isEmpty)
        #expect(await provider.typed.count == 2)
        #expect(await provider.terminals().count == 3)
    }

    @Test func aRestartForgetsAnswersPastTheirWindow() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: RunStore.fileName)
        let clock = StartClock()
        let first = try await store(EchoProvider(), url: url, now: clock.now).start(projectID, request("s1"), for: local)
        clock.advance(CreateRequestID.window - 1)
        let fresh = EchoProvider()
        #expect(try await store(fresh, url: url, now: clock.now).start(projectID, request("s1"), for: local) == fromDisk(first))
        clock.advance(1)
        let late = try await store(fresh, url: url, now: clock.now).start(projectID, request("s1"), for: local)
        #expect(late.started && late.run.id != first.run.id)
        #expect(await fresh.typed.count == 2)
    }

    // MARK: - Hand-off

    func plist<T: Codable>(_ value: T) throws -> T {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try PropertyListDecoder().decode(T.self, from: try encoder.encode(value))
    }

    @Test func aHandOffCarriesTheAnswersForWhatIsLeftOfTheirWindow() async throws {
        let provider = EchoProvider()
        let before = StartClock()
        let runs = try store(provider, now: before.now)
        let first = try await runs.start(projectID, request("s1"), for: local)
        before.advance(CreateRequestID.window - 10)
        let exported = try plist(await runs.exportStarts())
        #expect(exported.count == 1 && exported[0].response == first && exported[0].age == CreateRequestID.window - 10)

        let after = StartClock(Date(timeIntervalSince1970: 5_000_000))
        let fresh = EchoProvider()
        let next = try store(fresh, now: after.now)
        #expect(await next.restoreStarts(exported, elapsed: 5) == 1)
        after.advance(4)
        #expect(try await next.start(projectID, request("s1"), for: local) == first)
        #expect(await fresh.typed.isEmpty)
        after.advance(1)
        let late = try await next.start(projectID, request("s1"), for: local)
        #expect(late.started && late.run.id != first.run.id)
        #expect(await fresh.typed.count == 2)
    }

    @Test func aPendingStartCarriedByAHandOffIsNotStartedAgain() async throws {
        let pending = RememberedRunStart(caller: CreateOnce.callerKey(Self.batty), requestID: "s1", age: 2,
                                         projectId: projectID.lowercased(), runID: UUID().uuidString.lowercased())
        let provider = EchoProvider()
        let runs = try store(provider)
        #expect(await runs.restoreStarts([pending], elapsed: 1) == 1)
        let refused = await refusal { try await runs.start(projectID, request("s1"), for: local) }
        #expect(refused?.body.reason == RunRefusal.Reason.interrupted)
        #expect(await provider.terminals().isEmpty)
        let expired = RememberedRunStart(caller: pending.caller, requestID: "s2", age: CreateRequestID.window, projectId: pending.projectId)
        #expect(await runs.restoreStarts([expired]) == 0)
    }

    // MARK: - A create that joins a run

    @Test func aCreateJoiningARunThatCouldNotBeStoredAnswersItsTerminalToARepeat() async throws {
        let provider = EchoProvider()
        let runs = try store(provider)
        let tier = LocalTier(provider: provider, runs: runs)
        let run = try await runs.start(projectID, request(nil), for: local).run
        await runs.setFailsSaves(true)
        let create = CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id], purpose: .interactive, requestID: "c1")
        let failed = await refusal { try await tier.create(create, for: Self.batty) }
        #expect(failed?.status == 500)
        #expect(await provider.terminals().count == 4)
        let repeated = try await tier.create(create, for: Self.batty)
        #expect(repeated.terminal.labels[ProjectRuns.runLabel] == run.id)
        #expect(await provider.terminals().count == 4)
        let ids = await provider.terminals().map(\.id)
        #expect(ids.contains(repeated.terminal.id))
        // Without an id the failure is answered as before.
        var plain = create
        plain.requestID = nil
        #expect(await refusal { try await tier.create(plain, for: Self.batty) }?.status == 500)
    }
}
