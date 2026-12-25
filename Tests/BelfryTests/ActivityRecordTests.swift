// ActivityRecordTests.swift

import Foundation
import Testing
@testable import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell

@Suite struct ActivityRecordCodingTests {
    @Test func aRecordCarriesTheLastOutputAndInputTimes() throws {
        let output = Date(timeIntervalSince1970: 1_800_000_100)
        let input = Date(timeIntervalSince1970: 1_800_000_050)
        let info = TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), lastOutputAt: output,
                                columns: 80, rows: 24, lastInputAt: input)
        let record = TerminalRecord(info)
        #expect(record.lastOutputAt == output && record.lastInputAt == input)
        let decoded = try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(record))
        #expect(decoded == record)

        let old = try BelfryJSON.decoder().decode(TerminalRecord.self, from: Data(
            #"{"id": "t", "createdAt": "2027-01-15T08:00:00Z", "state": "lost"}"#.utf8))
        #expect(old.lastOutputAt == nil && old.lastInputAt == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ActivityRecordProviderTests {
    let client = ClientIdentity.local("test")

    func makeStore() throws -> (TerminalRecordStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try TerminalRecordStore(url: folder.appendingPathComponent(TerminalRecordStore.fileName)), folder)
    }

    func makeProvider(_ store: TerminalRecordStore, interval: TimeInterval) -> ShellProvider {
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false,
                                                        environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                        homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                                        records: store)
        configuration.recordActivityInterval = interval
        return ShellProvider(configuration: configuration)
    }

    /// Sends a line to `cat` and waits for both the terminal's echo and cat's copy, so no output
    /// is still on its way.
    func echo(_ line: String, through attachment: any TerminalAttachment) async {
        await attachment.receive(.input(Data("\(line)\n".utf8)))
        var seen = Data()
        for await frame in attachment.frames {
            if case .output(let bytes) = frame {
                seen.append(bytes)
                if String(decoding: seen, as: UTF8.self).components(separatedBy: line).count > 2 { break }
            }
        }
    }

    /// Kills the terminal and waits for its exit, whose record is written before `terminals()`
    /// answers, so no write lands after the test removes the folder (issue 0224).
    func end(_ id: String, _ provider: ShellProvider, attachment: any TerminalAttachment) async throws {
        try await provider.signal(id, SIGKILL, by: client)
        for await frame in attachment.frames {
            if case .exited = frame { break }
        }
        _ = await provider.terminals()
    }

    func live(_ id: String, _ provider: ShellProvider) async throws -> TerminalInfo {
        try #require(await provider.terminals().first { $0.id == id })
    }

    @Test func theFirstActivityIsRecordedAndLaterActivityWaitsForTheInterval() async throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = makeProvider(store, interval: 3600)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: client)
        let id = created.terminal.id
        #expect(store.record(id)?.lastInputAt == nil)

        let attachment = try await provider.attach(id, role: .controller, for: client)
        await echo("first", through: attachment)
        let first = try #require(store.record(id))
        #expect(first.lastInputAt != nil && first.lastOutputAt != nil)

        await echo("second", through: attachment)
        let now = try await live(id, provider)
        let after = try #require(store.record(id))
        #expect(try #require(now.lastOutputAt) > first.lastOutputAt!)
        #expect(after.lastOutputAt == first.lastOutputAt && after.lastInputAt == first.lastInputAt)

        try await end(id, provider, attachment: attachment)
        let ended = try #require(store.record(id))
        #expect(ended.state == .exited && ended.lastOutputAt == now.lastOutputAt && ended.lastInputAt == now.lastInputAt)
    }

    @Test func aZeroIntervalRecordsEveryActivity() async throws {
        let (store, folder) = try makeStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = makeProvider(store, interval: 0)
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/cat"]), for: client)
        let id = created.terminal.id
        let attachment = try await provider.attach(id, role: .controller, for: client)
        await echo("one", through: attachment)
        await echo("two", through: attachment)
        let now = try await live(id, provider)
        let record = try #require(store.record(id))
        #expect(record.lastOutputAt == now.lastOutputAt && record.lastInputAt == now.lastInputAt)
        try await end(id, provider, attachment: attachment)
    }
}
