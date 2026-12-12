// ProcessSamplingTests.swift

import BelfryProtocol
import BelfryServer
@testable import BelfryShell
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

/// A sampler whose answer the test sets, counting its calls.
final class FakeProcessSampler: TerminalProcessSampler, @unchecked Sendable {
    private let lock = NSLock()
    private var answer = TerminalProcessSample()
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func set(_ sample: TerminalProcessSample) { lock.withLock { answer = sample } }

    func sample(master: Int32, shell: Int32) -> TerminalProcessSample {
        let (sample, ready) = lock.withLock {
            count += 1
            let ready = waiters.filter { $0.0 <= count }.map(\.1)
            waiters.removeAll { $0.0 <= count }
            return (answer, ready)
        }
        ready.forEach { $0.resume() }
        return sample
    }

    /// Returns once `sample` has been called `calls` times in all.
    func waitForCalls(_ calls: Int) async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock {
                if count >= calls { return true }
                waiters.append((calls, continuation))
                return false
            }
            if done { continuation.resume() }
        }
    }
}

final class TerminalChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [TerminalInfo] = []

    func record(_ terminals: [TerminalInfo]) { lock.withLock { latest = terminals } }
    var terminals: [TerminalInfo] { lock.withLock { latest } }
}

@Suite(.timeLimit(.minutes(1)))
struct ProcessSamplingTests {
    let client = ClientIdentity(deviceName: "test")

    func makeProvider(_ sampling: ProcessSampling, changes: TerminalChanges? = nil) -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "PS1": "$ "],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                           processSampling: sampling, onChange: { changes?.record($0) }))
    }

    /// The next `metadata` frame.
    func nextMetadata(_ attachment: any TerminalAttachment) async throws -> TerminalMetadata {
        for await frame in attachment.frames {
            if case .metadata(let metadata) = frame { return metadata }
        }
        throw LoopbackError.streamEnded
    }

    /// Output frames until `text` has arrived in all.
    func awaitOutput(_ attachment: any TerminalAttachment, _ text: String) async throws {
        var received = ""
        for await frame in attachment.frames {
            if case .output(let bytes) = frame { received += String(decoding: bytes, as: UTF8.self) }
            if received.contains(text) { return }
        }
        throw LoopbackError.streamEnded
    }

    @Test func quietOutputSamplesAndSendsTheChange() async throws {
        let sampler = FakeProcessSampler()
        let clock = ManualDataClock()
        let changes = TerminalChanges()
        let provider = makeProvider(ProcessSampling(sampler: sampler, clock: clock), changes: changes)
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: client).terminal
        #expect(info.foregroundPid == info.pid)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)

        sampler.set(TerminalProcessSample(foregroundPid: 4242, workingDirectory: "/sampled/one"))
        await attachment.receive(.input(Data("x\n".utf8)))
        // The terminal's echo and cat's line can come as two chunks. Both must be in before the
        // clock moves, or a late one restarts the quiet wait at 500 ms and nothing ends it.
        try await awaitOutput(attachment, "x\r\nx\r\n")
        _ = await clock.sleepers { $0.contains(.milliseconds(500)) }
        clock.advance(by: .milliseconds(500))

        #expect(try await nextMetadata(attachment) == TerminalMetadata(workingDirectory: "/sampled/one", foregroundPid: 4242))
        let terminal = try #require(await provider.terminals().first)
        #expect(terminal.foregroundPid == 4242 && terminal.workingDirectory == "/sampled/one")
        #expect(changes.terminals.first?.foregroundPid == 4242)
        try await provider.terminate(info.id, by: client)
    }

    @Test func attachedTerminalsAreSampledEveryIntervalAndOnlyChangesAreSent() async throws {
        let sampler = FakeProcessSampler()
        let clock = ManualDataClock()
        let provider = makeProvider(ProcessSampling(sampler: sampler, clock: clock))
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: client).terminal
        sampler.set(TerminalProcessSample(foregroundPid: info.pid, workingDirectory: info.workingDirectory))
        let attachment = try await provider.attach(info.id, role: .controller, for: client)

        _ = await clock.sleepers { $0 == [.seconds(2)] }
        clock.advance(by: .seconds(2))
        await sampler.waitForCalls(1)
        _ = await clock.sleepers { $0 == [.seconds(4)] }

        sampler.set(TerminalProcessSample(foregroundPid: 777, workingDirectory: info.workingDirectory))
        clock.advance(by: .seconds(2))
        #expect(try await nextMetadata(attachment) == TerminalMetadata(foregroundPid: 777))
        #expect(await provider.terminals().first?.foregroundPid == 777)

        _ = await clock.sleepers { $0 == [.seconds(6)] }
        await attachment.detach()
        _ = await clock.sleepers { $0.isEmpty }
        try await provider.terminate(info.id, by: client)
    }

    /// The real sampler on a real shell: a job in the foreground, then the shell again.
    @Test func followsTheForegroundJobAndItsFolder() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("belfry-cwd-\(UUID().uuidString)")
        let sub = base.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let resolved = try #require(realpath(sub.path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
        let provider = makeProvider(ProcessSampling(quietDelay: .milliseconds(20), interval: .milliseconds(50)))
        let info = try await provider.create(CreateTerminalRequest(workingDirectory: base.path), for: client).terminal
        let shell = try #require(info.pid)
        let attachment = try await provider.attach(info.id, role: .controller, for: client)

        await attachment.receive(.input(Data("cd sub; cat\n".utf8)))
        var job: Int32?
        var directory: String?
        while job == nil || directory != resolved {
            let change = try await nextMetadata(attachment)
            if let pid = change.foregroundPid { job = pid == shell ? nil : pid }
            directory = change.workingDirectory ?? directory
        }
        #expect(ForegroundProcess.workingDirectory(of: try #require(job)) == resolved)

        await attachment.receive(.input(Data([0x04])))
        while try await nextMetadata(attachment).foregroundPid != shell {}
        #expect(await provider.terminals().first?.foregroundPid == shell)
        try await provider.terminate(info.id, by: client)
    }

    @Test func readsThisProcesssFolderAndNothingItMayNotSee() throws {
        let here = try #require(realpath(FileManager.default.currentDirectoryPath, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
        #expect(ForegroundProcess.workingDirectory(of: getpid()) == here)
        #expect(ForegroundProcess.workingDirectory(of: 0) == nil)
        #expect(ForegroundProcess.workingDirectory(of: 1) == nil)
        #expect(ForegroundProcess.group(ofTerminal: -1) == nil)
    }

    @Test func foregroundFieldsAreOptionalOnTheWire() throws {
        let frame = StreamFrame.metadata(TerminalMetadata(workingDirectory: "/tmp", foregroundPid: 123))
        #expect(try StreamFrame(decoding: frame.encoded()) == frame)
        #expect(try StreamFrame(decoding: Data([10]) + Data(#"{"title":"vim"}"#.utf8)) == .metadata(TerminalMetadata(title: "vim")))

        let old = #"{"id":"t","title":"t","createdAt":"2026-12-01T00:00:00Z","columns":80,"rows":24,"state":{"running":{}}}"#
        var info = try BelfryJSON.decoder().decode(TerminalInfo.self, from: Data(old.utf8))
        #expect(info.foregroundPid == nil)
        #expect(!String(decoding: try BelfryJSON.encoder().encode(info), as: UTF8.self).contains("foregroundPid"))
        info.foregroundPid = 99
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: BelfryJSON.encoder().encode(info)) == info)
    }
}
