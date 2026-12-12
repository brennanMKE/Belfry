// TerminalStatusFileTests.swift

import BelfryProtocol
import BelfryServer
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

@Suite(.timeLimit(.minutes(1)))
struct TerminalStatusFileTests {
    let client = ClientIdentity(deviceName: "test")

    func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func writesOnlyRunningTerminalsReadableByTheOwnerAlone() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = TerminalStatusFile(url: directory.appendingPathComponent("nested/status.json"))
        let started = Date(timeIntervalSince1970: 1_000_000)
        let terminals = [
            TerminalInfo(id: "a", title: "brew upgrade", command: "brew upgrade", pid: 42, createdAt: started, columns: 80, rows: 24),
            TerminalInfo(id: "b", title: "zsh", command: "zsh", pid: 43, createdAt: started, columns: 80, rows: 24,
                         state: .exited(code: 0)),
        ]
        let previous = umask(0o022)
        defer { umask(previous) }
        try file.write(terminals, hostPID: 7, now: Date(timeIntervalSince1970: 1_000_060))

        let status = try file.read()
        #expect(status == .init(version: 1, pid: 7, updatedAt: 1_000_060, terminals: [
            .init(id: "a", title: "brew upgrade", command: "brew upgrade", pid: 42, startedAt: 1_000_000),
        ]))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let parent = try FileManager.default.attributesOfItem(atPath: file.url.deletingLastPathComponent().path)
        #expect((parent[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.url.deletingLastPathComponent().path)
        #expect(leftovers == ["status.json"])

        try file.write([], hostPID: 7)
        #expect(try file.read().terminals.isEmpty)
        file.remove()
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func providerReportsStartsTitlesExitsAndForgets() async throws {
        let (changes, continuation) = AsyncStream.makeStream(of: [TerminalInfo].self)
        let provider = ShellProvider(configuration: .init(
            shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
            homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
            onChange: { continuation.yield($0) }))
        var iterator = changes.makeAsyncIterator()

        let info = try await provider.create(CreateTerminalRequest(command: "read line; printf '\\033]0;working\\007'; cat"), for: client)
        #expect(await iterator.next()?.map(\.id) == [info.id])

        let attachment = try await provider.attach(info.id, role: .controller, for: client)
        await attachment.receive(.input(Data("\n".utf8)))
        var titled: [TerminalInfo]?
        while titled == nil, let next = await iterator.next() {
            if next.first?.title == "working" { titled = next }
        }
        #expect(titled?.first?.state == .running)

        try await provider.terminate(info.id, by: client)
        var exited: [TerminalInfo]?
        while exited == nil, let next = await iterator.next() {
            if next.first?.state != .running { exited = next }
        }
        #expect(exited?.count == 1)

        try await provider.forget(info.id, by: client)
        #expect(await iterator.next()?.isEmpty == true)
    }
}
