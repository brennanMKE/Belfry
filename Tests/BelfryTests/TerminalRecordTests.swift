// TerminalRecordTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryCLIKit
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Synchronization
import Testing

/// A clock tests move by hand.
final class TestClock: Sendable {
    private let time: Mutex<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        time = Mutex(start)
    }

    var now: Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 = $0.addingTimeInterval(seconds) } }
    var function: @Sendable () -> Date { { self.now } }
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tr-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return folder
}

private func mode(_ path: String) -> mode_t {
    var info = stat()
    return stat(path, &info) == 0 ? info.st_mode & 0o777 : 0
}

@Suite struct TerminalRecordStoreTests {
    func record(_ id: String, at date: Date, state: TerminalLifecycle = .running, endedAt: Date? = nil) -> TerminalRecord {
        TerminalRecord(id: id, title: "sh", labels: ["k": "v"], creator: .local(client: "batty"), createdAt: date, state: state,
                       endedAt: endedAt, exitCode: state == .exited ? 3 : nil)
    }

    @Test func savesToAPrivateFileAndLoadsItBack() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = folder.appendingPathComponent("data")
        let url = data.appendingPathComponent(TerminalRecordStore.fileName)
        let clock = TestClock()
        let store = try TerminalRecordStore(url: url, now: clock.function)
        #expect(store.all().isEmpty)
        try store.save(record("a", at: clock.now))
        try store.save(record("b", at: clock.now.addingTimeInterval(1), state: .exited, endedAt: clock.now))
        #expect(mode(url.path) == 0o600 && mode(data.path) == 0o700)

        let again = try TerminalRecordStore(url: url, now: clock.function)
        #expect(again.all() == store.all())
        #expect(again.record("b")?.exitCode == 3)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(json?["version"] as? Int == 1 && (json?["records"] as? [Any])?.count == 2)

        try again.remove("a")
        try again.remove("missing")
        #expect(try TerminalRecordStore(url: url, now: clock.function).all().map(\.id) == ["b"])
    }

    @Test func endedRecordsGoAfterSevenDaysAndRunningOnesStay() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(TerminalRecordStore.fileName)
        let clock = TestClock()
        let store = try TerminalRecordStore(url: url, now: clock.function)
        try store.save(record("running", at: clock.now))
        try store.save(record("old", at: clock.now, state: .exited, endedAt: clock.now))
        clock.advance(3 * 24 * 3600)
        try store.save(record("newer", at: clock.now, state: .lost, endedAt: clock.now))

        clock.advance(4 * 24 * 3600 - 1)
        #expect(try store.prune().isEmpty)
        clock.advance(2)
        #expect(try store.prune() == ["old"])
        #expect(store.all().map(\.id) == ["running", "newer"])
        #expect(try TerminalRecordStore(url: url, now: clock.function).all().map(\.id) == ["running", "newer"])

        // A store loaded after the cutoff drops expired records as it loads.
        clock.advance(3 * 24 * 3600)
        #expect(try TerminalRecordStore(url: url, now: clock.function).all().map(\.id) == ["running"])
    }

    @Test func keepsAtMostMaxEndedDroppingTheOldest() throws {
        let clock = TestClock()
        let store = TerminalRecordStore(maxEnded: 2, now: clock.function)
        for index in 0..<4 {
            try store.save(record("e\(index)", at: clock.now, state: .exited, endedAt: clock.now.addingTimeInterval(Double(index))))
        }
        try store.save(record("r", at: clock.now))
        #expect(Set(store.all().map(\.id)) == ["e2", "e3", "r"])
    }

    @Test func marksRunningRecordsLostExceptTheAdoptedOnes() throws {
        let clock = TestClock()
        let store = TerminalRecordStore(now: clock.function)
        try store.save(record("adopted", at: clock.now))
        try store.save(record("gone", at: clock.now))
        try store.save(record("ended", at: clock.now, state: .exited, endedAt: clock.now))
        clock.advance(60)
        #expect(try store.markLost(except: ["adopted"], at: clock.now) == ["gone"])
        #expect(store.record("gone")?.state == .lost && store.record("gone")?.endedAt == clock.now)
        #expect(store.record("adopted")?.state == .running && store.record("ended")?.state == .exited)
    }

    @Test func anUnreadableFileIsNeverTakenForAnEmptyOne() throws {
        let folder = try temporaryFolder()
        defer {
            chmod(folder.appendingPathComponent(TerminalRecordStore.fileName).path, 0o600)
            try? FileManager.default.removeItem(at: folder)
        }
        let url = folder.appendingPathComponent(TerminalRecordStore.fileName)
        try Data("not json".utf8).write(to: url)
        #expect(throws: TerminalRecordStore.Error.unreadable("not a terminal records file")) { try TerminalRecordStore(url: url) }
        #expect(try Data(contentsOf: url) == Data("not json".utf8))

        try Data(#"{"version": 2, "records": []}"#.utf8).write(to: url)
        #expect(throws: TerminalRecordStore.Error.unreadable("format 2 is newer than this server's")) { try TerminalRecordStore(url: url) }

        try Data(#"{"version": 1, "records": []}"#.utf8).write(to: url)
        chmod(url.path, 0o000)
        #expect(throws: (TerminalRecordStore.Error).self) { try TerminalRecordStore(url: url) }
    }

    @Test func aHostMovesAnUnreadableFileAsideAndStartsWithNone() throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let url = URL(fileURLWithPath: folder).appendingPathComponent(TerminalRecordStore.fileName)
        try Data("junk".utf8).write(to: url)
        let host = try BelfryHost(configuration: RunningHost.configuration(folder: folder))
        #expect(host.records.all().isEmpty)
        let aside = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix("terminal-records.unreadable-") }
        #expect(aside.count == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(aside[0])) == Data("junk".utf8))
    }
}

@Suite struct TerminalRecordCodingTests {
    @Test func recordsAndStatusesRoundTripAndTolerateMissingAndNewValues() throws {
        let record = TerminalRecord(id: "t1", title: "zsh", labels: ["batty.pane": "p1"], creator: .device(name: "book", keyHash: "ab"),
                                    kind: .terminal, purpose: .agent, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                    state: .exited, endedAt: Date(timeIntervalSince1970: 1_800_000_060), exitCode: 137, signal: 9,
                                    outputOffset: 42)
        let status = TerminalRecordStatus(id: "t1", state: .exited, record: record)
        let data = try BelfryJSON.encoder().encode(TerminalStatusResponse(terminals: [status, .unknown("x")]))
        #expect(try BelfryJSON.decoder().decode(TerminalStatusResponse.self, from: data).terminals == [status, .unknown("x")])
        #expect(String(decoding: try BelfryJSON.encoder().encode(TerminalRecordStatus.unknown("x")), as: UTF8.self)
                    == #"{"id":"x","state":"unknown"}"#)
        #expect(status.exitCode == 137 && status.signal == 9 && status.endedAt == record.endedAt)

        let minimal = try BelfryJSON.decoder().decode(TerminalRecord.self, from: Data(
            #"{"id": "t", "createdAt": "2027-01-15T08:00:00Z", "state": "lost"}"#.utf8))
        #expect(minimal.state == .lost && minimal.labels.isEmpty && minimal.kind == .terminal && minimal.purpose == .interactive)
        let future = try BelfryJSON.decoder().decode(TerminalRecordStatus.self, from: Data(#"{"id": "t", "state": "paused"}"#.utf8))
        #expect(future.state == .unknown)
    }

    @Test func serverInfoCarriesTheInstanceIDOnlyWhenSet() throws {
        let old = try BelfryJSON.decoder().decode(ServerInfo.self, from: Data(
            #"{"name": "mini", "serverVersion": "x", "protocolMin": 1, "protocolMax": 1, "keyHash": "ab"}"#.utf8))
        #expect(old.instanceID == nil)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(old), as: UTF8.self).contains("instanceID"))
        let info = ServerInfo(name: "mini", serverVersion: "x", keyHash: "ab", instanceID: "i-1")
        #expect(try BelfryJSON.decoder().decode(ServerInfo.self, from: try BelfryJSON.encoder().encode(info)).instanceID == "i-1")
        #expect(ServerInfo.makeInstanceID() != ServerInfo.makeInstanceID())
        #expect([ServerCapability.terminalStatus, ServerCapability.terminalRecords, ServerCapability.serverInstanceID]
                    == ["terminals.status", "terminals.records", "server.instanceID"])
        #expect(BelfryPaths.terminalStatus == "/v1/terminals/status" && BelfryPaths.terminal("t1") == "/v1/terminals/t1")
    }

    @Test func aHandOffStateFromBeforeRecordsStillReads() throws {
        let info = TerminalInfo(id: "t", title: "sh", createdAt: Date(), columns: 80, rows: 24, state: .exited(code: 3))
        let terminal = ShellProvider.HandoffState.Terminal(info: info, masterFD: nil, secrets: ProcessSecrets.generate(),
                                                           clientMetadata: nil, scrollback: Data(), trimmed: false,
                                                           outputOffset: 0, grid: TerminalGrid(columns: 80, rows: 24),
                                                           endedOrder: 1, terminating: false, endedAt: nil, signal: nil)
        let encoded = try PropertyListEncoder().encode(ShellProvider.HandoffState(exits: 1, terminals: [terminal]))
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: encoded)
        #expect(decoded.terminals.first?.endedAt == nil && decoded.terminals.first?.signal == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct TerminalStatusRouteTests {
    @Test func statusByIDAndInBatchesFollowsWhatTheDeviceMaySee() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        let provider = EchoProvider()
        try await LoopbackServer.with(pairedClients: [book, air], provider: provider) { server in
            let bookClient = server.client(book)
            let airClient = server.client(air)
            let info = try await bookClient.info()
            #expect(info.offers(ServerCapability.terminalStatus) && !info.offers(ServerCapability.terminalRecords))

            let mine = try await bookClient.create(CreateTerminalRequest(command: "echo", labels: ["pane": "1"]))
            let local = try await provider.create(CreateTerminalRequest(command: "local"), for: ClientIdentity(deviceName: "server user"))
            let endedAt = Date(timeIntervalSince1970: 1_800_000_000)
            await provider.setRecord(TerminalRecord(id: "lostone", title: "sh", creator: .device(name: "client", keyHash: book.pin.hex),
                                                    createdAt: endedAt.addingTimeInterval(-60), state: .lost, endedAt: endedAt))
            await provider.setRecord(TerminalRecord(id: "lostlocal", title: "sh", createdAt: endedAt, state: .lost, endedAt: endedAt))

            let running = try await bookClient.terminalStatus(mine.id)
            #expect(running.state == .running && running.terminal?.id == mine.id && running.record?.labels == ["pane": "1"])
            #expect(running.record?.creator == .device(name: "client", keyHash: book.pin.hex))
            #expect(try await bookClient.terminalStatus("nope") == .unknown("nope"))
            // Hidden reads exactly like never existed.
            #expect(try await bookClient.terminalStatus(local.id) == .unknown(local.id))
            #expect(try await bookClient.terminalStatus("lostlocal") == .unknown("lostlocal"))
            let lost = try await bookClient.terminalStatus("lostone")
            #expect(lost.state == .lost && lost.endedAt == endedAt && lost.terminal == nil)
            // Another standard device sees the other device's terminals, not local ones.
            #expect(try await airClient.terminalStatus(mine.id).state == .running)
            try server.server.setPermissions([.controlOwn], for: air.pin)
            #expect(try await airClient.terminalStatus(mine.id) == .unknown(mine.id))
            #expect(try await airClient.terminalStatus("lostone") == .unknown("lostone"))

            try await bookClient.terminate(mine.id)
            let exited = try await bookClient.terminalStatus(mine.id)
            #expect(exited.state == .exited && exited.exitCode == 0)

            let batch = try await bookClient.terminalStatuses([mine.id, "nope", local.id, "lostone", mine.id])
            #expect(batch.map(\.id) == [mine.id, "nope", local.id, "lostone", mine.id])
            #expect(batch.map(\.state) == [.exited, .unknown, .unknown, .lost, .exited])
            #expect(try await bookClient.terminalStatuses([]).isEmpty)
            let tooMany = (0...TerminalStatusRequest.maxIDs).map { "t\($0)" }
            await #expect(throws: BelfryClientError.http(status: 400, message: "at most \(TerminalStatusRequest.maxIDs) ids", code: BelfryErrorCode.invalidRequest)) {
                _ = try await bookClient.terminalStatuses(tooMany)
            }

            try await bookClient.forget(mine.id)
            #expect(try await bookClient.terminalStatus(mine.id) == .unknown(mine.id))
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ShellProviderRecordTests {
    let client = ClientIdentity.local("test")

    func makeProvider(_ store: TerminalRecordStore) -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                           records: store))
    }

    /// Until the exit frame, then until the provider has finished handling the exit (it sends the
    /// frame before it saves the record, in the same actor turn).
    func waitForExit(_ attachment: any TerminalAttachment, _ provider: ShellProvider) async {
        for await frame in attachment.frames {
            if case .exited = frame { break }
        }
        _ = await provider.terminals()
    }

    func status(_ id: String, _ provider: ShellProvider) async -> TerminalRecordStatus {
        await TerminalStatusLookup.statuses([id], in: provider) { _ in true }[0]
    }

    @Test func recordsFollowATerminalFromCreateToForgetAndSurviveARestartAsLost() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(TerminalRecordStore.fileName)
        let store = try TerminalRecordStore(url: url)
        let provider = makeProvider(store)
        #expect(provider.keepsTerminalRecords)

        let exits = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; echo out; exit 3"],
                                                                      labels: ["role": "exits"]), for: client)
        let killed = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: client)
        let survivor = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"], labels: ["role": "cat"]), for: client)
        #expect(store.record(exits.terminal.id)?.state == .running && store.record(exits.terminal.id)?.labels == ["role": "exits"])
        try await provider.annotate(survivor.terminal.id, .labels(["role": "renamed"]))
        #expect(store.record(survivor.terminal.id)?.labels == ["role": "renamed"])

        let attachment = try await provider.attach(exits.terminal.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        await waitForExit(attachment, provider)
        let exitedRecord = try #require(store.record(exits.terminal.id))
        #expect(exitedRecord.state == .exited && exitedRecord.exitCode == 3 && exitedRecord.signal == nil)
        #expect(exitedRecord.endedAt != nil && (exitedRecord.outputOffset ?? 0) > 0)
        let exited = await status(exits.terminal.id, provider)
        // The list says when it ended, as its record does (issue 0258); the running ones don't.
        let listed = await provider.terminals()
        #expect(listed.first { $0.id == exits.terminal.id }?.endedAt == exitedRecord.endedAt)
        #expect(listed.filter { $0.state == .running }.count == 2 && listed.filter { $0.endedAt != nil }.count == 1)
        #expect(exited.state == .exited && exited.exitCode == 3 && exited.terminal != nil)

        let killedStream = try await provider.attach(killed.terminal.id, role: .observer, for: client)
        try await provider.signal(killed.terminal.id, SIGKILL, by: client)
        await waitForExit(killedStream, provider)
        #expect(store.record(killed.terminal.id)?.exitCode == 137 && store.record(killed.terminal.id)?.signal == SIGKILL)
        try await provider.forget(killed.terminal.id, by: client)
        #expect(store.record(killed.terminal.id) == nil)
        #expect(await status(killed.terminal.id, provider) == .unknown(killed.terminal.id))
        #expect(await status(survivor.terminal.id, provider).state == .running)

        // A new process over the same folder, with no hand-off: the running one is lost.
        let restartedAt = Date()
        let restarted = makeProvider(try TerminalRecordStore(url: url))
        #expect(await restarted.reconcileRecords(at: restartedAt) == [survivor.terminal.id])
        let lost = await status(survivor.terminal.id, restarted)
        #expect(lost.state == .lost && lost.endedAt == restartedAt && lost.terminal == nil && lost.record?.labels == ["role": "renamed"])
        let stillExited = await status(exits.terminal.id, restarted)
        #expect(stillExited.state == .exited && stillExited.exitCode == 3)
        #expect(abs((stillExited.endedAt ?? .distantPast).timeIntervalSince(exitedRecord.endedAt ?? .distantFuture)) < 1)
        #expect(await status(killed.terminal.id, restarted) == .unknown(killed.terminal.id))

        let survivorStream = try await provider.attach(survivor.terminal.id, role: .observer, for: client)
        try await provider.terminate(survivor.terminal.id, by: client)
        await waitForExit(survivorStream, provider)
    }

    @Test func anEndTimeIsOptionalOnTheWireAndHasACapability() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        var info = TerminalInfo(id: "t1", title: "sh", createdAt: at, columns: 80, rows: 24)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(info), as: UTF8.self).contains("endedAt"))
        info.state = .exited(code: 0)
        info.endedAt = at.addingTimeInterval(60)
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: BelfryJSON.encoder().encode(info))
        #expect(decoded == info && TerminalRecord(info).endedAt == info.endedAt)
        #expect(BelfryServer.features(of: makeProvider(try TerminalRecordStore(records: []))).contains(ServerCapability.terminalsEndedAt))
        #expect(!BelfryServer.features(of: EchoProvider()).contains(ServerCapability.terminalsEndedAt))
    }

    @Test func aRecordsFileIsReadByTheNextImageAfterAHandOff() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(TerminalRecordStore.fileName)
        let provider = makeProvider(try TerminalRecordStore(url: url))
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; exit 4"]), for: client)
        let attachment = try await provider.attach(created.terminal.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        await waitForExit(attachment, provider)
        let endedAt = try #require(try TerminalRecordStore(url: url).record(created.terminal.id)?.endedAt)

        let state = await provider.prepareHandoff()
        #expect(state.terminals.first?.endedAt != nil)
        var old = state
        old.terminals[0].endedAt = nil
        let restored = makeProvider(try TerminalRecordStore(url: url))
        _ = await restored.adopt(old)
        #expect(await restored.reconcileRecords(at: Date()).isEmpty)
        // An image before 0097 sent no end time; the record on disk still has it.
        let adopted = await status(created.terminal.id, restored)
        #expect(adopted.state == .exited && adopted.endedAt == endedAt)
        let ended = try #require(await provider.terminals().first?.endedAt)
        let kept = makeProvider(try TerminalRecordStore(url: url))
        _ = await kept.adopt(state)
        #expect(await kept.terminals().first?.endedAt == ended)
        // An image before 0258 handed off a terminal without it.
        old.terminals[0].info.endedAt = nil
        let older = makeProvider(try TerminalRecordStore(url: url))
        _ = await older.adopt(old)
        #expect(await older.terminals().first?.endedAt == endedAt)
        await provider.cancelHandoff()
    }
}

@Suite(.timeLimit(.minutes(1))) struct HostRecordTests {
    @Test func aRestartedHostReportsItsEarlierTerminalsAsLostWithANewInstanceID() async throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let first = try await RunningHost.start(RunningHost.configuration(folder: folder), folder: folder)
        let firstInfo = first.host.api?.served(first.host.api!.configuration.info)
        #expect(firstInfo?.instanceID == first.host.configuration.instanceID)
        #expect(firstInfo?.offers(ServerCapability.terminalRecords) == true && firstInfo?.offers(ServerCapability.serverInstanceID) == true)
        let local = UnixSocketLocalTierClient(socketPath: first.ready.socketPath, client: "test")
        let created = try await local.create(LocalCreateRequest(arguments: ["/bin/cat"]))
        #expect(try await local.terminalStatus(created.terminal.id).state == .running)
        #expect(try await local.serverStatus().instanceID == first.host.configuration.instanceID)
        try await first.shutdown(endingTerminals: false)

        let second = try await RunningHost.start(RunningHost.configuration(folder: folder), folder: folder)
        #expect(second.host.configuration.instanceID != first.host.configuration.instanceID)
        let again = UnixSocketLocalTierClient(socketPath: second.ready.socketPath, client: "test")
        let statuses = try await again.terminalStatuses([created.terminal.id, "nope"])
        #expect(statuses.map(\.state) == [.lost, .unknown])
        #expect(abs((statuses[0].endedAt ?? .distantPast).timeIntervalSince(second.host.startedAt)) < 1)
        try await second.shutdown()
        await RunningHost.endTerminals(first.host.provider)
    }
}
#endif
