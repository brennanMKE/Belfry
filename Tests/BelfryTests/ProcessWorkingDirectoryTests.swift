// ProcessWorkingDirectoryTests.swift

// The Darwin readers: macOS only.
#if canImport(Darwin)
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfrySystem
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

/// `processes/1` `process`: `ProcessDetail.workingDirectory`, its group and its capability.
@Suite(.timeLimit(.minutes(1))) struct ProcessWorkingDirectoryTests {
    static let now = ProcessesServiceTests.now

    func caller() -> Caller {
        Caller(device: PairedDevice(pin: KeyPin(hex: String(repeating: "c", count: 64)), name: "book", pairedAt: Date(),
                                    permissions: .controlOwn))
    }

    func open(_ pid: Int32) throws -> DataOpen {
        DataOpen(service: DataServiceName.processes, version: ProcessesService.version, topic: ProcessesService.processTopic,
                 params: try JSONValue(encoding: ProcessParams(target: .pid(pid))))
    }

    func snapshot(_ plan: DataSubscriptionPlan) async throws -> (ProcessSnapshot, JSONValue) {
        let data = try await plan.sample()
        return (try BelfryJSON.decoder().decode(ProcessSnapshot.self, from: data),
                try BelfryJSON.decoder().decode(JSONValue.self, from: data))
    }

    @Test func theGroupAndCapabilityArePinned() {
        #expect(ProcessesService.Group.workingDirectory == "workingDirectory")
        #expect(ServerCapability.processesWorkingDirectory == "processes.workingDirectory")
        #expect(DarwinProcessReader().detailGroups.last == ProcessesService.Group.workingDirectory)
        #expect(ProcessesDataService(reader: DarwinProcessReader()).features == [ServerCapability.processesWorkingDirectory])
        // A reader that doesn't fill the group doesn't advertise it.
        #expect(ProcessesDataService(reader: FakeProcessReader([])).features.isEmpty)
    }

    @Test func detailEncodesTheWorkingDirectoryAndOlderPayloadsDecode() throws {
        func object(_ detail: ProcessDetail) throws -> [String: JSONValue] {
            guard case .object(let object) = try JSONValue(encoding: detail) else { return [:] }
            return object
        }
        let with = ProcessDetail(pid: 7, name: "zsh", startedAt: Self.now, memoryMetric: .physFootprint,
                                 workingDirectory: "/Users/me/src")
        #expect(try object(with)["workingDirectory"] == .string("/Users/me/src"))
        #expect(try BelfryJSON.decoder().decode(ProcessDetail.self, from: BelfryJSON.encoder().encode(with)) == with)
        let without = ProcessDetail(pid: 7, name: "zsh", startedAt: Self.now, memoryMetric: .physFootprint)
        #expect(try object(without)["workingDirectory"] == nil)

        // An older server's detail has no such key.
        let older = try BelfryJSON.decoder().decode(ProcessDetail.self, from: Data("""
            {"pid":1,"name":"a","startedAt":"2026-12-09T00:00:00Z","memoryMetric":"physFootprint","threadCount":2}
            """.utf8))
        #expect(older.workingDirectory == nil && older.threadCount == 2)
    }

    @Test func aFollowedChildReportsTheFolderItRunsIn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let resolved = try #require(folder.path.withCString { realpath($0, nil) })
        defer { free(resolved) }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.currentDirectoryURL = folder
        let input = Pipe()
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }

        let service = ProcessesDataService(reader: DarwinProcessReader(), now: { Self.now })
        let plan = try await service.subscribe(try open(child.processIdentifier), for: caller())
        #expect(plan.opened.groups?.contains(ProcessesService.Group.workingDirectory) == true)
        let (running, json) = try await snapshot(plan)
        #expect(running.runState == .running && running.pid == child.processIdentifier)
        #expect(running.process?.workingDirectory == String(cString: resolved))
        guard case .object(let top) = json, case .object(let process) = top["process"] else {
            Issue.record("not the process shape")
            return
        }
        #expect(process["workingDirectory"] == .string(String(cString: resolved)))

        // Gone: exited keeps the last reading, and a fresh read has no folder.
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        let (exited, _) = try await snapshot(plan)
        #expect(exited.runState == .exited && exited.process?.workingDirectory == String(cString: resolved))
        #expect(ForegroundProcess.workingDirectory(of: child.processIdentifier) == nil)
    }

    @Test func aFolderThatCantBeReadIsLeftOut() async throws {
        let reader = DarwinProcessReader(workingDirectory: { _ in nil })
        guard case .found(let me) = reader.inspect(getpid()) else {
            Issue.record("can't inspect this process")
            return
        }
        #expect(me.workingDirectory == nil && me.threadCount != nil)

        let plan = try await ProcessesDataService(reader: reader, now: { Self.now }).subscribe(try open(getpid()), for: caller())
        let (running, json) = try await snapshot(plan)
        #expect(running.runState == .running && running.process?.workingDirectory == nil)
        guard case .object(let top) = json, case .object(let process) = top["process"] else {
            Issue.record("not the process shape")
            return
        }
        #expect(process["workingDirectory"] == nil && process["threadCount"] != nil)

        // Another user's process: nothing is read past its owner, folder included.
        #expect(DarwinProcessReader().inspect(1) == .permissionDenied)
        #expect(ForegroundProcess.workingDirectory(of: 1) == nil)
    }
}
#endif
