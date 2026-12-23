// OutputFloodTests.swift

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

/// Issue 0210: a program that prints faster than its output is handled is held back by the PTY,
/// not buffered in the host.
@Suite(.timeLimit(.minutes(1)))
struct OutputFloodTests {
    let client = ClientIdentity.local("test")

    @Test func readingStopsWhileAWindowOfOutputWaitsAndGoesOnOnceItIsConsumed() async throws {
        let process = try PTYProcess(path: "/usr/bin/yes", arguments: ["yes", "flood"], environment: ["PATH=/usr/bin:/bin"],
                                     workingDirectory: "/", grid: TerminalGrid(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0))
        try await withHangGuard(.seconds(30), "reading held") { await process.waitUntilHeld() }
        let window = PTYProcess.outputWindow
        let (waiting, more) = try await withHangGuard(.seconds(30), "output after consuming") {
            var iterator = process.events.makeAsyncIterator()
            var waiting = 0
            while waiting < window, let event = await iterator.next() {
                if case .output(let bytes) = event { waiting += bytes.count }
            }
            process.consumed(waiting)
            var more = 0
            while more < 4 * window, let event = await iterator.next() {
                if case .output(let bytes) = event {
                    more += bytes.count
                    process.consumed(bytes.count)
                }
            }
            return (waiting, more)
        }
        #expect(waiting >= window && waiting < window + 64 * 1024)
        #expect(more >= 4 * window)
        process.signal(SIGKILL)
        try await withHangGuard(.seconds(30), "exit") {
            for await event in process.events { if case .exited = event { return } }
        }
    }

    @Test func aHeldTerminalThatExitsStillReportsItsExit() async throws {
        let process = try PTYProcess(path: "/usr/bin/yes", arguments: ["yes", "flood"], environment: ["PATH=/usr/bin:/bin"],
                                     workingDirectory: "/", grid: TerminalGrid(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0))
        try await withHangGuard(.seconds(30), "reading held") { await process.waitUntilHeld() }
        process.signal(SIGKILL)
        let code = try await withHangGuard(.seconds(30), "exit while held") { () -> Int32? in
            for await event in process.events { if case .exited(let code, _) = event { return code } }
            return nil
        }
        #expect(code == 128 + SIGKILL)
    }

    @Test func aProviderHandlesEveryByteOfAFloodAndItsExit() async throws {
        let (changes, sink) = AsyncStream<[TerminalInfo]>.makeStream()
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false, environment: ["PATH": "/usr/bin:/bin"],
                                                        homeDirectory: NSTemporaryDirectory())
        configuration.onChange = { sink.yield($0) }
        let provider = ShellProvider(configuration: configuration)
        let total = 2 << 20
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["/bin/sh", "-c", "yes | head -c \(total)"]), for: client)
        try await withHangGuard(.seconds(30), "the flood's exit") {
            for await terminals in changes where terminals.contains(where: { $0.id == created.terminal.id && $0.state != .running }) {
                return
            }
        }
        // `yes` prints "y\n"; the PTY makes each newline \r\n.
        let offset = await provider.outputOffset(of: created.terminal.id)
        #expect(offset.map { $0 >= UInt64(total / 2 * 3) } == true, "\(String(describing: offset))")
    }
}
