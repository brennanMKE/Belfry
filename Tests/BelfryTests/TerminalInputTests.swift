// TerminalInputTests.swift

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

/// Issue 0191 on real PTYs: pastes closed when their controller goes, the input limit, and
/// unwritten input carried across a hand-off.
@Suite(.timeLimit(.minutes(1)))
struct TerminalInputTests {
    let client = ClientIdentity.local("test")
    static let start = "\u{1b}[200~"
    static let end = "\u{1b}[201~"

    func makeProvider(inputLimit: Int = ShellProvider.defaultInputLimit,
                      maxPaste: Int = ShellProvider.defaultMaxPasteBytes) -> ShellProvider {
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false,
                                                        environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                        homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200))
        configuration.inputLimit = inputLimit
        configuration.maxPasteBytes = maxPaste
        return ShellProvider(configuration: configuration)
    }

    /// A terminal that echoes its input byte for byte once it prints `R`; with `gate`, only after
    /// a byte arrives on that FIFO, so input piles up until then.
    func echoTerminal(_ provider: ShellProvider, gate: String? = nil) async throws -> String {
        let wait = gate.map { "head -c 1 '\($0)' >/dev/null; " } ?? ""
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["/bin/sh", "-c", "stty raw -echo; printf R; \(wait)exec cat"]), for: client)
        return created.terminal.id
    }

    final class Echo: @unchecked Sendable {
        var bytes = Data()
        var frames: [StreamFrame] = []
    }

    /// Frames until `done`, keeping the output after the `R` the terminal prints when ready.
    func read(_ attachment: any TerminalAttachment, into echo: Echo, until done: @escaping @Sendable (Echo) -> Bool) async throws {
        try await withHangGuard(.seconds(30), "terminal output") {
            for await frame in attachment.frames {
                echo.frames.append(frame)
                if case .output(let bytes) = frame { echo.bytes.append(bytes) }
                if done(echo) { return }
            }
            throw LoopbackError.streamEnded
        }
    }

    func ready(_ attachment: any TerminalAttachment) async throws {
        let echo = Echo()
        try await read(attachment, into: echo) { $0.bytes.contains(UInt8(ascii: "R")) }
    }

    func expectEcho(_ attachment: any TerminalAttachment, _ expected: String) async throws {
        let echo = Echo()
        try await read(attachment, into: echo) { $0.bytes.count >= expected.utf8.count }
        #expect(String(decoding: echo.bytes, as: UTF8.self) == expected)
    }

    @Test func aControllerDemotedMidPasteHasItsPasteClosedBeforeTheNextInput() async throws {
        let provider = makeProvider()
        let id = try await echoTerminal(provider)
        let first = try await provider.attach(id, role: .controller, for: client)
        try await ready(first)
        await first.receive(.input(Data((Self.start + "abc").utf8)))
        let second = try await provider.attach(id, role: .controller, for: .local("other"))
        await second.receive(.input(Data("x".utf8)))
        try await expectEcho(second, Self.start + "abc" + Self.end + "x")
        try await provider.terminate(id, by: client)
    }

    @Test func aControllerDetachedMidPasteWithSplitMarkersHasItsPasteClosed() async throws {
        let provider = makeProvider()
        let id = try await echoTerminal(provider)
        let first = try await provider.attach(id, role: .controller, for: client)
        try await ready(first)
        for piece in ["\u{1b}[2", "00~ab", "c"] { await first.receive(.input(Data(piece.utf8))) }
        await first.detach()
        let second = try await provider.attach(id, role: .controller, for: client)
        await second.receive(.input(Data("x".utf8)))
        try await expectEcho(second, Self.start + "abc" + Self.end + "x")
        try await provider.terminate(id, by: client)
    }

    @Test func aControllerLeavingWithNoPasteOpenAddsNothing() async throws {
        let provider = makeProvider()
        let id = try await echoTerminal(provider)
        let first = try await provider.attach(id, role: .controller, for: client)
        try await ready(first)
        await first.receive(.input(Data((Self.start + "a" + Self.end + "\u{1b}[20").utf8)))
        try await provider.releaseControl(id)
        let second = try await provider.attach(id, role: .controller, for: client)
        await second.receive(.input(Data("x".utf8)))
        try await expectEcho(second, Self.start + "a" + Self.end + "\u{1b}[20x")
        try await provider.terminate(id, by: client)
    }

    func makeFIFO() throws -> String {
        let path = NSTemporaryDirectory() + "belfry-gate-\(UUID().uuidString.prefix(8))"
        try #require(mkfifo(path, 0o600) == 0)
        return path
    }

    func releaseGate(_ fifo: String) throws {
        let fd = open(fifo, O_WRONLY)
        try #require(fd >= 0)
        _ = SystemCall.write(fd, "g", 1)
        close(fd)
    }

    @Test func inputOverTheLimitIsRefusedWholeAndAPasteThatMightNotFitIsRefusedEntirely() async throws {
        let frame = 64 << 10
        let provider = makeProvider(inputLimit: 4 * frame, maxPaste: frame)
        let fifo = try makeFIFO()
        defer { unlink(fifo) }
        let id = try await echoTerminal(provider, gate: fifo)
        let attachment = try await provider.attach(id, role: .controller, for: client)
        try await ready(attachment)
        var sent = Data()
        for seq in UInt64(1)...5 {
            let bytes = Data(repeating: UInt8(ascii: "a") + UInt8(seq), count: frame)
            if seq <= 4 { sent.append(bytes) }
            await attachment.receive(.sequencedInput(seq: seq, bytes))
        }
        await attachment.receive(.sequencedInput(seq: 6, Data((Self.start + "secret").utf8)))
        await attachment.receive(.sequencedInput(seq: 7, Data(("more" + Self.end).utf8)))
        await attachment.receive(.input(Data((Self.start + "plain").utf8)))
        await attachment.receive(.input(Data(("more" + Self.end).utf8)))
        try releaseGate(fifo)
        let echo = Echo()
        let total = sent.count
        try await read(attachment, into: echo) { echo in
            echo.bytes.count >= total && echo.frames.count(where: { if case .inputAck = $0 { true } else { false } }) >= 4
        }
        #expect(echo.bytes == sent)
        let acks = echo.frames.compactMap { frame -> UInt64? in if case .inputAck(let seq) = frame { seq } else { nil } }
        #expect(acks == [1, 2, 3, 4])
        let errors = echo.frames.compactMap { frame -> String? in if case .error(let text) = frame { text } else { nil } }
        #expect(errors == [
            "input refused: the terminal has too much input waiting (limit 262144 bytes); this frame's input is not written (seq 5)",
            "paste refused: the terminal has too much input waiting to take a paste of up to 65536 bytes (limit 262144 bytes); none of the paste is written (seq 6)",
            "paste refused: this frame is part of a refused paste and is not written (seq 7)",
            "paste refused: the terminal has too much input waiting to take a paste of up to 65536 bytes (limit 262144 bytes); none of the paste is written",
        ])
        // Nothing of the refused pastes reached the program, so it isn't in paste mode.
        await attachment.receive(.input(Data("z".utf8)))
        try await expectEcho(attachment, "z")
        try await provider.terminate(id, by: client)
    }

    @Test func aHandOffCarriesInputNotYetWrittenAndTheNewImageWritesItFirst() async throws {
        let provider = makeProvider()
        let fifo = try makeFIFO()
        defer { unlink(fifo) }
        let id = try await echoTerminal(provider, gate: fifo)
        let attachment = try await provider.attach(id, role: .controller, for: client)
        try await ready(attachment)
        var sent = Data()
        for index in 0..<8 {
            let bytes = Data((0..<(32 << 10)).map { UInt8(($0 + index) % 251) })
            sent.append(bytes)
            await attachment.receive(.input(bytes))
        }
        await attachment.receive(.input(Data((Self.start + "half a paste").utf8)))
        sent.append(Data((Self.start + "half a paste" + Self.end).utf8))

        var state = await provider.prepareHandoff()
        await attachment.detach()
        let unwritten = try #require(state.terminals.first?.unwrittenInput)
        #expect(unwritten.count > 0 && sent.suffix(unwritten.count) == unwritten)
        // The old image keeps its master until it is gone; the new one gets its own descriptor.
        let fd = try #require(state.terminals[0].masterFD)
        state.terminals[0].masterFD = dup(fd)

        let next = makeProvider()
        #expect(await next.adopt(state).running == [id])
        let again = try await next.attach(id, role: .controller, for: client)
        try releaseGate(fifo)
        let echo = Echo()
        let total = sent.count
        try await read(again, into: echo) { $0.bytes.count >= total }
        #expect(echo.bytes == sent)
        try await next.terminate(id, by: client)
        _ = try await read(again, into: Echo()) { echo in echo.frames.contains { if case .exited = $0 { true } else { false } } }
        await provider.cancelHandoff()
    }

    @Test func aHandOffCarriesTypedInputNotTypedYet() async throws {
        let clock = ManualDataClock()
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false,
                                                        environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                        homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200))
        configuration.typedInputClock = clock
        let provider = ShellProvider(configuration: configuration)
        let fifo = try makeFIFO()
        defer { unlink(fifo) }
        let created = try await provider.create(
            CreateTerminalRequest(command: "head -c 1 '\(fifo)' >/dev/null; stty raw -echo; printf R; exec cat", input: "typed"),
            for: client)
        var state = await provider.prepareHandoff()
        #expect(state.terminals.first?.typedInput == Data("typed".utf8))
        let fd = try #require(state.terminals[0].masterFD)
        state.terminals[0].masterFD = dup(fd)

        let next = ShellProvider(configuration: configuration)
        #expect(await next.adopt(state).running == [created.id])
        let attachment = try await next.attach(created.id, role: .controller, for: client)
        try releaseGate(fifo)
        let echo = Echo()
        try await read(attachment, into: echo) { $0.bytes.contains(UInt8(ascii: "R")) }
        // sh never turns bracketed paste on: the new image's wait falls back to keystrokes.
        #expect(await clock.sleepers() == [.seconds(3)])
        clock.advance(by: .seconds(3))
        try await read(attachment, into: echo) { String(decoding: $0.bytes, as: UTF8.self).contains("Rtyped") }
        try await next.terminate(created.id, by: client)
        await provider.cancelHandoff()
    }

    /// Issue 0211: input that reaches the provider after its stream was demoted (the server checked
    /// the role just before) is refused out loud, so a `sequencedInput` sender isn't left waiting.
    @Test func inputFromADemotedControllerIsRefusedWithAnError() async throws {
        let provider = makeProvider()
        let id = try await echoTerminal(provider)
        let first = try await provider.attach(id, role: .controller, for: client)
        try await ready(first)
        let second = try await provider.attach(id, role: .controller, for: .local("other"))
        await first.receive(.sequencedInput(seq: 9, Data("late".utf8)))
        let echo = Echo()
        try await read(first, into: echo) { echo in echo.frames.contains { if case .error = $0 { true } else { false } } }
        #expect(echo.frames.contains(.error("observers can't send input or resize")))
        #expect(!echo.frames.contains(.inputAck(seq: 9)))
        await second.receive(.input(Data("x".utf8)))
        try await expectEcho(second, "x")
        try await provider.terminate(id, by: client)
    }

    @Test func anOlderImagesStateWithoutInputStillDecodes() throws {
        let terminal = ShellProvider.HandoffState.Terminal(
            info: TerminalInfo(id: "t1", title: "sh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24), masterFD: nil,
            secrets: ProcessSecrets.generate(), clientMetadata: nil, scrollback: Data(), trimmed: false, outputOffset: 0,
            grid: TerminalGrid(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0), endedOrder: nil, terminating: false,
            endedAt: nil, signal: nil, unwrittenInput: Data("x".utf8), typedInput: Data("y".utf8))
        let encoded = try PropertyListEncoder().encode(ShellProvider.HandoffState(exits: 0, terminals: [terminal]))
        var plist = try #require(PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        var terminals = try #require(plist["terminals"] as? [[String: Any]])
        #expect(terminals[0]["unwrittenInput"] != nil && terminals[0]["typedInput"] != nil)
        terminals[0]["unwrittenInput"] = nil
        terminals[0]["typedInput"] = nil
        plist["terminals"] = terminals
        let old = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: old)
        #expect(decoded.terminals.first?.unwrittenInput == nil && decoded.terminals.first?.typedInput == nil)
    }
}
