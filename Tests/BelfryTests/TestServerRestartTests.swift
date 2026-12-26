// TestServerRestartTests.swift

import BelfryCLIKit
@testable import BelfryHost
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

/// Issue 0255: a test server stopped and started again with `--restart <home>` keeps its key,
/// pairings, port and data and loses its terminals, as after a real restart.
@Suite struct TestServerRestartOptionTests {
    @Test func parsesTheRestartFlags() throws {
        let restart = try TestServerOptions.parse(["--json", "--restart", "/tmp/belfry-test-abc123", "--keep-home", "--exit-with-stdin"])
        #expect(restart.restart?.path == "/tmp/belfry-test-abc123" && restart.keepsHome && restart.json && restart.exitsWithStdin)
        #expect(try TestServerOptions.parse(["--keep-home"]).keepsHome)
        #expect(try TestServerOptions.parse([]).keepsHome == false)
        for flag in [["--instance", "test-x"], ["--temp-dir", "/tmp"], ["--devices", "2"], ["--permissions", "none"],
                     ["--pairing-seconds", "60"], ["--resume", "/tmp/belfry-test-abc123"]] {
            #expect(throws: HostOptions.ParseError.self) { try TestServerOptions.parse(["--restart", "/tmp/belfry-test-abc123"] + flag) }
        }
        let exec = try TestServerOptions.parse(["--restart", "/tmp/belfry-test-abc123", Handoff.adoptFlag, "7"])
        #expect(exec.adoptFD == 7 && exec.restart != nil)
    }

    /// The record is written when the server is ready, 0600, and a restart from it serves the same
    /// key and port in-process; a home with no record, or one that still serves, is refused.
    @Test func aStoppedServerRestartsFromItsRecord() async throws {
        let sandbox = try TestServerTests.Sandbox()
        defer { sandbox.remove() }
        var options = sandbox.options
        options.keepsHome = true
        let first = try await TestServerTests.Running.start(try sandbox.make(options))
        let home = URL(fileURLWithPath: first.ready.home)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(first.ready.restarts == 0 && first.ready.lastStart == TestServerStart.start && first.ready.keepsHome == true)
        #expect(first.ready.capabilities == [ServerCapability.testServerHandoff, ServerCapability.testServerRestart])
        let record = TestServerRecord.url(in: home)
        let mode = try FileManager.default.attributesOfItem(atPath: record.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(throws: TestServerError.self) {
            try TestServer(restarting: home, keepsHome: false, variant: .beta, registry: sandbox.registry)
        }
        first.stop.yield()
        first.stop.finish()
        try await first.task.value
        await first.server.endTerminals()

        let wrong = try TestServerTests.Sandbox()
        defer { wrong.remove() }
        let empty = wrong.root.appendingPathComponent("belfry-test-empty1")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(throws: TestServerError.self) {
            try TestServer(restarting: empty, keepsHome: false, variant: .beta, registry: sandbox.registry)
        }
        #expect(throws: TestServerError.self) {
            try TestServer(restarting: home, keepsHome: false, variant: .prod, registry: sandbox.registry)
        }

        let next = try TestServer(restarting: home, keepsHome: false, variant: .beta, registry: sandbox.registry,
                                  shell: .init(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin"],
                                               homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
        #expect(next.keepsHome)
        let second = try await TestServerTests.Running.start(next)
        #expect(second.ready.pin == first.ready.pin && second.ready.port == first.ready.port)
        #expect(second.ready.home == first.ready.home && second.ready.instance == first.ready.instance)
        #expect(second.ready.restarts == 1 && second.ready.lastStart == TestServerStart.restart && second.ready.handoffs == 0)
        #expect(second.server.host.configuration.instanceID != first.server.host.configuration.instanceID)
        try await second.shutdown()
    }
}

/// Issue 0255 end to end, with the real `belfry-host-beta`: stopped (SIGTERM with `--keep-home`, or
/// SIGKILL) and started again with `--restart`, a test server serves the same key, pairings, port
/// and data, its terminals are gone, and run starts behave as after a real restart.
@Suite(.timeLimit(.minutes(3)), .serialized)
struct TestServerRestartTests {
    static let tests = "tests"

    func local(_ ready: TestServerReady) -> UnixSocketLocalTierClient {
        UnixSocketLocalTierClient(socketPath: ready.socket, client: Self.tests)
    }

    func refusal(_ body: () async throws -> some Any) async -> RunRefusal? {
        do {
            _ = try await body()
            return nil
        } catch let refusal as RunRefusal {
            return refusal
        } catch {
            Issue.record("expected a RunRefusal, got \(error)")
            return nil
        }
    }

    #if canImport(BelfryRemoteCLI)
    @Test func aRestartedTestServerKeepsItsKeyPairingsAndDataAndLosesItsTerminals() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("btrp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let projectID = UUID().uuidString
        let project = BelfryProject(id: projectID, name: "Restart", folder: folder.path, tabs: [BelfryProject.Tab(title: "Shell")])
        let start = { (id: String) in RunStartRequest(definition: RunDefinition(inline: project.json), requestID: id) }

        let server = try TestServerProcess(["--keep-home"])
        defer { server.stop() }
        let first = try await server.ready(1)
        let home = URL(fileURLWithPath: first.home)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(first.capabilities == [ServerCapability.testServerHandoff, ServerCapability.testServerRestart])
        #expect(first.restarts == 0 && first.lastStart == TestServerStart.start && first.keepsHome == true)
        let client = try await TestServerHandoffTests.Client.pair(first)
        defer { try? FileManager.default.removeItem(at: client.folder) }
        let created = try await client.client.create(CreateTerminalRequest(command: "/bin/cat")).terminal
        let device = created.id
        let cat = try #require(created.pid)
        let started = try await local(first).startRun(projectID, start("s1"))
        #expect(started.started && started.run.state == .running)
        let slot = try #require(started.run.slots.first?.slot)

        // A second --restart while it serves is refused, and leaves it serving.
        let early = try TestServerProcess(["--restart", first.home])
        defer { early.stop() }
        try await early.lines.wait("the refusal") { $0.contains { $0.contains("still serves") } }
        try await early.exited()
        #expect(early.process.terminationStatus == 2)

        // SIGTERM with --keep-home: it exits as a real host does (its shells hung up), its home stays.
        server.stop()
        #expect(server.process.terminationStatus == 0)
        try await awaitExit(of: cat, "the device's shell's exit")
        // The exit can come before the reader has taken the last stderr line.
        try await server.lines.wait("the kept home") { $0.contains { $0.contains("kept \(first.home)") } }
        #expect(FileManager.default.fileExists(atPath: TestServerRecord.url(in: home).path))

        // Cut off while creating, as a server that stopped mid-start leaves them.
        let startsURL = home.appendingPathComponent(RunStore.startsFileName)
        var stored = try BelfryJSON.decoder().decode(StoredRunStarts.self, from: try Data(contentsOf: startsURL))
        let caller = try #require(stored.starts.first { $0.requestID == "s1" }?.caller)
        stored.starts.append(RememberedRunStart(caller: caller, requestID: "cut-start", age: 1, projectId: projectID.lowercased(),
                                                runID: UUID().uuidString))
        stored.restarts = (stored.restarts ?? []) + [RememberedRunStart(caller: caller, requestID: "cut-restart", age: 1,
                                                                        projectId: projectID.lowercased(), runID: started.run.id, slot: slot)]
        try PrivateFile.write(try BelfryJSON.encoder().encode(stored), to: startsURL)

        let restarted = try TestServerProcess(["--restart", first.home])
        defer { restarted.stop() }
        let second = try await restarted.ready(1)
        #expect(second.pid == restarted.pid && second.pid != first.pid)
        #expect(second.pin == first.pin && second.port == first.port && second.home == first.home && second.instance == first.instance)
        #expect(second.socket == first.socket && second.pairingCodes == first.pairingCodes)
        #expect(second.restarts == 1 && second.lastStart == TestServerStart.restart && second.keepsHome == true)
        #expect(second.handoffs == 0 && second.takeBacks == 0 && second.lastHandoff == nil)

        // The paired device reaches it with the same pin; nothing runs any more.
        #expect(try await client.client.terminals().allSatisfy { $0.state != .running })
        #expect(try await local(second).terminalStatuses([device]).map(\.state) == [.lost])
        #expect(try await local(second).terminals(labels: [:]).allSatisfy { $0.state != .running })
        let status = try await local(second).run(projectID)
        #expect(status.id == started.run.id && status.state == .lost)

        // The answered start is answered from disk; the cut-off start and restart are refused.
        let again = try await local(second).startRun(projectID, start("s1"))
        #expect(again.started && again.run.id == started.run.id && again.results.allSatisfy { $0.terminal == nil })
        let cut = await refusal { try await local(second).startRun(projectID, start("cut-start")) }
        #expect(cut?.reason == RunRefusal.Reason.interrupted)
        let cutRestart = await refusal {
            try await local(second).restartRunSlot(projectID, slot: slot, RunRestartRequest(requestID: "cut-restart"))
        }
        #expect(cutRestart?.reason == RunRefusal.Reason.interrupted)
        #expect(try await local(second).terminals(labels: [:]).allSatisfy { $0.state != .running })

        // SIGKILL, as a crash: the home stays, and the next restart counts on.
        let shell = try #require(try await local(second).create(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x"])).terminal.pid)
        #expect(kill(restarted.pid, SIGKILL) == 0)
        try await restarted.exited()
        try await awaitExit(of: shell, "the shell's exit after the crash")
        let crashed = try TestServerProcess(["--restart", first.home])
        defer { crashed.stop() }
        let third = try await crashed.ready(1)
        #expect(third.restarts == 2 && third.pin == first.pin && third.port == first.port && third.keepsHome == true)
        #expect(try await client.client.terminals().allSatisfy { $0.state != .running })
        #expect(try await local(third).run(projectID).id == started.run.id)

        crashed.stop()
        #expect(crashed.process.terminationStatus == 0)
        #expect(FileManager.default.fileExists(atPath: first.home))
    }
    #endif

    /// Without --keep-home a SIGTERM deletes the home, as before; a restart of a home with no
    /// record refuses and leaves it alone.
    @Test func withoutKeepHomeTheHomeGoesAndARestartRefuses() async throws {
        let server = try TestServerProcess([])
        defer { server.stop() }
        let ready = try await server.ready(1)
        defer { try? FileManager.default.removeItem(atPath: ready.home) }
        #expect(ready.keepsHome == false && ready.restarts == 0)
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: ready.home))

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-test-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let refused = try TestServerProcess(["--restart", home.path])
        defer { refused.stop() }
        try await refused.lines.wait("the refusal") { $0.contains { $0.contains("has no \(TestServerRecord.fileName)") } }
        try await refused.exited()
        #expect(refused.process.terminationStatus == 2)
        #expect(FileManager.default.fileExists(atPath: home.path))
    }
}

/// Issue 0255: only a test server writes `test-server.json` and the key in it. A real host that
/// runs, serves a terminal and stops as a restart would leaves none anywhere in its data.
@Suite struct TestServerRecordScopeTests {
    @Test func aRealHostNeverWritesATestServerRecord() async throws {
        let folder = try RunningHost.makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let running = try await RunningHost.start(RunningHost.configuration(folder: folder), folder: folder)
        _ = try await running.host.provider.create(CreateTerminalRequest(), for: .local("record-scope"))
        try await running.shutdown(endingTerminals: false)
        await RunningHost.endTerminals(running.host.provider)
        let names = FileManager.default.enumerator(atPath: folder)?.compactMap { ($0 as? String).map { URL(fileURLWithPath: $0).lastPathComponent } } ?? []
        #expect(!names.isEmpty)
        #expect(!names.contains(TestServerRecord.fileName))
    }
}
