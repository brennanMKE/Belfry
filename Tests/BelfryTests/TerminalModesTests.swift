// TerminalModesTests.swift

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
import Testing

/// Issue 0192: the modes a program set are followed through its output, so a client that
/// reattaches after they fell out of the replay still sends keys, pastes and mouse events the
/// way the program expects.
@Suite struct TerminalModesTests {
    static let esc = "\u{1B}"

    func modes(_ text: String) -> TerminalModes {
        var modes = TerminalModes()
        modes.feed(Data(text.utf8))
        return modes
    }

    /// A fresh tracker fed `restore` is in the same modes.
    func expectRestores(_ modes: TerminalModes, sourceLocation: SourceLocation = #_sourceLocation) {
        var fresh = TerminalModes()
        fresh.feed(modes.restore)
        #expect(fresh.setModes == modes.setModes, sourceLocation: sourceLocation)
        #expect(fresh.alternateScreen == modes.alternateScreen, sourceLocation: sourceLocation)
        #expect(fresh.mainKitty == modes.mainKitty && fresh.alternateKitty == modes.alternateKitty, sourceLocation: sourceLocation)
        #expect(fresh.modifyOtherKeys == modes.modifyOtherKeys, sourceLocation: sourceLocation)
        #expect(fresh.restore == modes.restore, sourceLocation: sourceLocation)
    }

    static let everyMode = "\(esc)[?1h\(esc)=\(esc)[?1000;1006h\(esc)[?1004h\(esc)[?2004h\(esc)[>1u\(esc)[>4;2m\(esc)[?1049h\(esc)[>3u"

    @Test func everyModeIsFollowedAcrossChunkBoundaries() {
        var split = TerminalModes()
        for byte in Data(Self.everyMode.utf8) { split.feed(Data([byte])) }
        let whole = modes(Self.everyMode)
        #expect(split == whole)
        #expect(whole.setModes == [1, 66, 1000, 1006, 1004, 2004])
        #expect(whole.alternateScreen && whole.mainKitty.entries == [0, 1] && whole.alternateKitty.entries == [0, 3])
        #expect(whole.modifyOtherKeys == 2)
        let e = Self.esc
        #expect(String(decoding: whole.restore, as: UTF8.self)
            == "\(e)[<8u\(e)[>1u\(e)[?1049h\(e)[<8u\(e)[>3u\(e)[?1h\(e)=\(e)[?1000h\(e)[?1006h\(e)[?1004h\(e)[?2004h\(e)[>4;2m")
        expectRestores(whole)
    }

    @Test func eachMouseAndKeyModeAndTheOtherAlternateScreens() {
        for mode in [1, 9, 66, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 1016, 2004] {
            let tracked = modes("\(Self.esc)[?\(mode)h")
            #expect(tracked.setModes == [mode])
            expectRestores(tracked)
            #expect(modes("\(Self.esc)[?\(mode)h\(Self.esc)[?\(mode)l").isDefault)
        }
        for mode in [47, 1047, 1049] {
            #expect(modes("\(Self.esc)[?\(mode)h").alternateScreen)
            #expect(!modes("\(Self.esc)[?\(mode)h\(Self.esc)[?\(mode)l").alternateScreen)
        }
        #expect(modes("\(Self.esc)[?25l\(Self.esc)[?7h\(Self.esc)[?2026h").isDefault)
        #expect(modes("\(Self.esc)=\(Self.esc)>").isDefault)
    }

    @Test func aSetThenClearedModeIsNotRestored() {
        let tracked = modes("\(Self.esc)[?2004h\(Self.esc)[?1000h text \(Self.esc)[?2004l")
        #expect(tracked.setModes == [1000])
        #expect(String(decoding: tracked.restore, as: UTF8.self) == "\(Self.esc)[?1000h")
    }

    @Test func aLaterMouseModeComesLastSoItWinsWhereTheyExcludeEachOther() {
        #expect(modes("\(Self.esc)[?1000h\(Self.esc)[?1002h").setModes == [1000, 1002])
        #expect(modes("\(Self.esc)[?1000h\(Self.esc)[?1002h\(Self.esc)[?1000h").setModes == [1002, 1000])
    }

    @Test func aFullResetClearsEverythingAndASoftResetTheKeys() {
        #expect(modes(Self.everyMode + "\(Self.esc)c").isDefault)
        #expect(modes(Self.everyMode + "\(Self.esc)c").restore.isEmpty)
        let soft = modes(Self.everyMode + "\(Self.esc)[!p")
        #expect(soft.setModes == [1000, 1006, 1004, 2004] && soft.alternateScreen && soft.modifyOtherKeys == 2)
        // Not a soft reset: other intermediates or a private marker.
        #expect(modes("\(Self.esc)[?1h\(Self.esc)[?!p\(Self.esc)[\"p").setModes == [1])
    }

    @Test func theKittyStackPushesPopsAndSetsPerScreen() {
        let e = Self.esc
        var tracked = modes("\(e)[>1u\(e)[>3u\(e)[>5u")
        #expect(tracked.mainKitty.entries == [0, 1, 3, 5])
        tracked.feed(Data("\(e)[<u".utf8))
        #expect(tracked.mainKitty.entries == [0, 1, 3])
        tracked.feed(Data("\(e)[=4;2u".utf8))
        #expect(tracked.mainKitty.entries == [0, 1, 7])
        tracked.feed(Data("\(e)[=1;3u".utf8))
        #expect(tracked.mainKitty.entries == [0, 1, 6])
        tracked.feed(Data("\(e)[=9u".utf8))
        #expect(tracked.mainKitty.entries == [0, 1, 9])
        tracked.feed(Data("\(e)[?1049h\(e)[>2u\(e)[?u\(e)[u".utf8))
        #expect(tracked.mainKitty.entries == [0, 1, 9] && tracked.alternateKitty.entries == [0, 2])
        expectRestores(tracked)
        tracked.feed(Data("\(e)[<5u\(e)[?1049l\(e)[<2u".utf8))
        #expect(tracked.alternateKitty.isDefault && tracked.mainKitty.isDefault && tracked.isDefault)
        #expect(modes("\(e)[=5u").mainKitty.entries == [5])
        expectRestores(modes("\(e)[=5u\(e)[>1u"))
        // The oldest entry goes past eight.
        let deep = modes((1...10).map { "\(e)[>\($0)u" }.joined())
        #expect(deep.mainKitty.entries == [3, 4, 5, 6, 7, 8, 9, 10])
        expectRestores(deep)
    }

    @Test func sequencesInsideStringPayloadsAreNotModes() {
        let e = Self.esc
        #expect(modes("\(e)]0;title [?2004h\u{07}").isDefault)
        #expect(modes("\(e)_Gf=100;[?1000h\u{07}[?1004h\(e)\\").isDefault)
        #expect(modes("\(e)P[?1004h\(e)\\").isDefault)
        // As in a terminal, an escape that isn't the terminator ends the string, so these count.
        #expect(modes("\(e)]0;title\(e)[?2004h").setModes == [2004])
        #expect(modes("\(e)Ptmux;\(e)\(e)[?1004h\(e)\\").setModes == [1004])
        #expect(modes("\(e)]0;cut\u{18}\(e)[?1h").setModes == [1])
        #expect(modes("\(e)[?20\u{18}04h").isDefault)
        #expect(modes("\(e)(B\(e)[?1h").setModes == [1])
        #expect(modes("\(e)#8\(e)=").setModes == [66])
        #expect(modes("\(e)[" + String(repeating: "1;", count: 40) + "?2004h").isDefault)
    }

    @Test func itRoundTripsAndADamagedStateReadsAsUsable() throws {
        let partial = modes(Self.everyMode + "\(Self.esc)[?20")
        let encoded = try PropertyListEncoder().encode(partial)
        var decoded = try PropertyListDecoder().decode(TerminalModes.self, from: encoded)
        #expect(decoded == partial)
        decoded.feed(Data("04l".utf8))
        #expect(!decoded.isSet(2004))
        let damaged = Data(#"{"setModes":[2004,2004,5,1],"parse":"later","mainKitty":{"entries":[99,1,2,3,4,5,6,7,8,9]},"modifyOtherKeys":9}"#.utf8)
        let read = try JSONDecoder().decode(TerminalModes.self, from: damaged)
        #expect(read.setModes == [2004, 1] && read.mainKitty.entries == [2, 3, 4, 5, 6, 7, 8, 9] && read.modifyOtherKeys == 4)
        #expect(try JSONDecoder().decode(TerminalModes.self, from: Data("{}".utf8)).isDefault)
    }

    @Test func restoringAnyStateGivesTheSameState() {
        let pieces = ["\(Self.esc)[?1h", "\(Self.esc)[?1l", "\(Self.esc)=", "\(Self.esc)>", "\(Self.esc)[?1000h", "\(Self.esc)[?1002h",
                      "\(Self.esc)[?1000l", "\(Self.esc)[?2004h", "\(Self.esc)[?1049h", "\(Self.esc)[?1049l", "\(Self.esc)[>1u",
                      "\(Self.esc)[>6u", "\(Self.esc)[<u", "\(Self.esc)[=3;2u", "\(Self.esc)[>4;1m", "\(Self.esc)c", "\(Self.esc)[!p", "text\r\n"]
        var generator = SplitMix(seed: 0x0192)
        for _ in 0..<500 {
            let text = (0..<Int(generator.next() % 24)).map { _ in pieces[Int(generator.next() % UInt64(pieces.count))] }.joined()
            expectRestores(modes(text))
        }
    }

    @Test func framesAndFieldsRoundTrip() throws {
        let progress = StreamFrame.inputProgress(InputProgress(written: 3, accepted: 5))
        #expect(try StreamFrame(decoding: progress.encoded()) == progress)
        #expect(try StreamFrame(decoding: StreamFrame.inputProgress(InputProgress()).encoded()) == .inputProgress(InputProgress()))
        let position = ReplayPosition(start: 1, end: 2, truncated: true, droppedBytes: 1, restore: "\(Self.esc)[?2004h")
        #expect(try StreamFrame(decoding: StreamFrame.replayPosition(position).encoded()) == .replayPosition(position))
        let older = try JSONDecoder().decode(ReplayPosition.self, from: Data(#"{"start":1,"end":2,"truncated":false,"droppedBytes":0}"#.utf8))
        #expect(older.restore == nil)
        #expect(!StreamGate.isLiveServerFrame(progress))
    }
}

/// The same on real PTYs through `ShellProvider`: replay windows smaller than the output, a
/// resume with `since`, a hand-off, and each client's `sequencedInput` progress.
@Suite(.timeLimit(.minutes(1)))
struct ShellProviderModesTests {
    let client = ClientIdentity.local("test")
    static let esc = "\u{1B}"
    /// About 13 KiB of plain lines, far more than the 4 KiB kept.
    static let flood = "i=0; while [ $i -lt 300 ]; do echo \"line $i padding padding padding padding\"; i=$((i+1)); done"

    func makeProvider(scrollback: Int = 4096, handoffBudget: Int = ShellProvider.defaultHandoffScrollbackBudget) -> ShellProvider {
        var configuration = ShellProvider.Configuration(shell: "/bin/sh", loginShell: false,
                                                        environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                        homeDirectory: NSTemporaryDirectory(), scrollbackLimit: scrollback,
                                                        terminateGrace: .milliseconds(200))
        configuration.handoffScrollbackBudget = handoffBudget
        return ShellProvider(configuration: configuration)
    }

    final class Seen: @unchecked Sendable {
        var bytes = Data()
        var frames: [StreamFrame] = []
    }

    /// Runs `script` (printf escapes allowed), then prints `END` and waits in `cat`. Returns the
    /// id and every byte it printed, as one client saw it from the start.
    func run(_ provider: ShellProvider, _ script: String) async throws -> (id: String, output: Data) {
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["/bin/sh", "-c", "stty raw -echo; \(script); printf 'E''ND'; exec cat"]), for: client)
        let watcher = try await provider.attach(created.terminal.id, role: .observer, for: client)
        try #require(watcher.replayEndOffset == UInt64(watcher.replay.count))
        let seen = Seen()
        seen.bytes = watcher.replay
        if seen.bytes.suffix(3) != Data("END".utf8) {
            try await read(watcher, into: seen) { $0.bytes.suffix(3) == Data("END".utf8) }
        }
        await watcher.detach()
        return (created.terminal.id, seen.bytes)
    }

    func read(_ attachment: any TerminalAttachment, into seen: Seen, until done: @escaping @Sendable (Seen) -> Bool) async throws {
        try await withHangGuard(.seconds(30), "terminal output") {
            for await frame in attachment.frames {
                seen.frames.append(frame)
                if case .output(let bytes) = frame { seen.bytes.append(bytes) }
                if done(seen) { return }
            }
            throw LoopbackError.streamEnded
        }
    }

    func tracked(_ data: Data) -> TerminalModes {
        var modes = TerminalModes()
        modes.feed(data)
        return modes
    }

    /// What a fresh client ends up in after the attach's opening frames, without `since`.
    func clientModes(_ attachment: any TerminalAttachment) -> (modes: TerminalModes, replay: Data, frames: [StreamFrame]) {
        let frames = BelfryServer.openingFrames(for: attachment)
        var modes = TerminalModes()
        var replay = Data()
        for case .replay(let bytes) in frames {
            modes.feed(bytes)
            replay.append(bytes)
        }
        return (modes, replay, frames)
    }

    func sameModes(_ a: TerminalModes, _ b: TerminalModes) -> Bool { a.restore == b.restore }

    @Test func everyModeSurvivesAReplayWindowSmallerThanTheOutput() async throws {
        let provider = makeProvider()
        let set = "printf '\\033[?1h\\033=\\033[?1000h\\033[?1006h\\033[?1004h\\033[?2004h\\033[>1u\\033[>4;2m\\033[?1049h\\033[>3u'"
        let (id, output) = try await run(provider, "\(set); \(Self.flood)")
        let attachment = try await provider.attach(id, role: .observer, for: client)
        let (modes, replay, frames) = clientModes(attachment)
        #expect(!replay.isEmpty && attachment.replay.count <= 4096 && output.count > 12_000)
        #expect(attachment.replay.range(of: Data("\u{1B}[?2004h".utf8)) == nil)
        #expect(frames.dropFirst().first == .replay(attachment.replayRestore))
        let expected = tracked(output)
        #expect(expected.setModes == [1, 66, 1000, 1006, 1004, 2004] && expected.alternateScreen)
        #expect(sameModes(modes, expected))
        await attachment.detach()
        try await provider.terminate(id, by: client)
    }

    @Test func aResetBeforeOrInsideTheWindowRestoresNothing() async throws {
        let provider = makeProvider()
        let set = "printf '\\033[?2004h\\033[?1049h\\033[>1u'"
        let before = try await run(provider, "\(set); printf '\\033c'; \(Self.flood)")
        let inside = try await run(provider, "\(set); \(Self.flood); printf '\\033c'")
        let soft = try await run(provider, "printf '\\033[?1h\\033=\\033[?2004h'; \(Self.flood); printf '\\033[!p'")
        for (id, output) in [before, inside, soft] {
            let attachment = try await provider.attach(id, role: .observer, for: client)
            #expect(sameModes(clientModes(attachment).modes, tracked(output)))
            await attachment.detach()
        }
        #expect(tracked(before.output).isDefault && tracked(inside.output).isDefault)
        let attachment = try await provider.attach(before.id, role: .observer, for: client)
        #expect(attachment.replayRestore.isEmpty)
        await attachment.detach()
        #expect(tracked(soft.output).setModes == [2004])
        for id in [before.id, inside.id, soft.id] { try await provider.terminate(id, by: client) }
    }

    @Test func theKittyStackBeforeTheWindowIsRebuiltUnderPopsInsideIt() async throws {
        let provider = makeProvider()
        let (id, output) = try await run(provider, "printf '\\033[>1u\\033[>3u'; \(Self.flood); printf '\\033[<u'")
        let attachment = try await provider.attach(id, role: .observer, for: client)
        #expect(String(decoding: attachment.replayRestore, as: UTF8.self) == "\u{1B}[<8u\u{1B}[>1u\u{1B}[>3u")
        let modes = clientModes(attachment).modes
        #expect(modes.mainKitty.entries == [0, 1] && sameModes(modes, tracked(output)))
        await attachment.detach()
        try await provider.terminate(id, by: client)
    }

    @Test func aModeSetAndClearedInsideTheWindowIsNotRestored() async throws {
        let provider = makeProvider()
        let (id, output) = try await run(provider, "printf '\\033[?1000h'; \(Self.flood); printf '\\033[?1004h\\033[?2004hx\\033[?2004l'")
        let attachment = try await provider.attach(id, role: .observer, for: client)
        #expect(String(decoding: attachment.replayRestore, as: UTF8.self) == "\u{1B}[?1000h")
        let modes = clientModes(attachment).modes
        #expect(modes.setModes == [1000, 1004] && sameModes(modes, tracked(output)))
        await attachment.detach()
        try await provider.terminate(id, by: client)
    }

    @Test func aResumeWithSinceGetsNoRestoreAndAFullReplayGetsItInThePosition() async throws {
        let provider = makeProvider()
        let (id, output) = try await run(provider, "printf '\\033[?2004h\\033[?1049h'; \(Self.flood)")
        let end = try #require(await provider.outputOffset(of: id))
        #expect(end == UInt64(output.count))
        let attachment = try await provider.attach(id, role: .observer, for: client)
        let restore = String(decoding: attachment.replayRestore, as: UTF8.self)
        #expect(restore == "\u{1B}[?1049h\u{1B}[?2004h")

        let resumed = BelfryServer.openingFrames(for: attachment, replay: StreamReplayRequest(since: end, resume: true))
        #expect(resumed.first == .replayPosition(ReplayPosition(start: end, end: end, truncated: false, droppedBytes: 0)))
        #expect(!resumed.contains { if case .replay = $0 { true } else { false } })

        let start = end - UInt64(attachment.replay.count)
        for request in [StreamReplayRequest(since: 0), StreamReplayRequest(since: 0, resume: true),
                        StreamReplayRequest(since: start)] {
            let frames = BelfryServer.openingFrames(for: attachment, replay: request)
            guard case .replayPosition(let position) = frames.first else { Issue.record("no position"); continue }
            #expect(position.start == start && position.restore == restore)
            var cursor = StreamOutputCursor()
            var replay = Data()
            for frame in frames {
                cursor.track(frame)
                if case .replay(let bytes) = frame { replay.append(bytes) }
            }
            #expect(replay == attachment.replay && cursor.offset == end)
            var client = TerminalModes()
            client.feed(Data((position.restore ?? "").utf8) + replay)
            #expect(sameModes(client, tracked(output)))
        }
        // A resume from inside the window continues the client's own modes.
        let inside = BelfryServer.openingFrames(for: attachment, replay: StreamReplayRequest(since: start + 10, resume: true))
        guard case .replayPosition(let position) = inside.first else { Issue.record("no position"); return }
        #expect(position.restore == nil && position.start == start + 10)
        await attachment.detach()
        try await provider.terminate(id, by: client)
    }

    @Test func theModesSurviveAHandoff() async throws {
        let provider = makeProvider()
        let (id, output) = try await run(provider, "printf '\\033[?2004h\\033[>1u\\033[?1049h\\033[?1000h'; \(Self.flood)")
        var state = await provider.prepareHandoff()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        state = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try encoder.encode(state))
        #expect(state.terminals.first?.modes?.restore == tracked(output.prefix(output.count - state.terminals[0].scrollback.count)).restore)
        let fd = try #require(state.terminals[0].masterFD)
        state.terminals[0].masterFD = dup(fd)
        let next = makeProvider()
        #expect(await next.adopt(state).running == [id])
        let attachment = try await next.attach(id, role: .observer, for: client)
        #expect(sameModes(clientModes(attachment).modes, tracked(output)))
        #expect(!attachment.replayRestore.isEmpty)
        await attachment.detach()

        // An older image's state has no modes: the replay is raw, as before.
        state.terminals[0].modes = nil
        state.terminals[0].masterFD = nil
        state.terminals[0].info.state = .exited(code: 0)
        let older = makeProvider()
        _ = await older.adopt(state)
        let tail = try await older.outputTail(id, maxBytes: 1 << 20)
        #expect(tail.bytes == state.terminals[0].scrollback)
        try await next.terminate(id, by: client)
        await provider.cancelHandoff()
    }

    @Test func aHandoffCarriesAtMostItsBudgetAndCutsOnlyTheState() async throws {
        #expect(ShellProvider.handoffCaps(["a": 10, "b": 100, "c": 50], budget: 160) == [:])
        #expect(ShellProvider.handoffCaps(["a": 10, "b": 100, "c": 50], budget: 70) == ["b": 30, "c": 30])
        #expect(ShellProvider.handoffCaps(["a": 10, "b": 100, "c": 50], budget: 20) == ["a": 6, "b": 6, "c": 6])
        // Ended terminals (oldest first) are cut to their floor before any running one is cut.
        let sizes = ["a": 100, "b": 100, "c": 100]
        #expect(ShellProvider.handoffCaps(sizes, ended: ["a", "b"], endedBytes: 10, budget: 300) == [:])
        #expect(ShellProvider.handoffCaps(sizes, ended: ["a", "b"], endedBytes: 10, budget: 250) == ["a": 10])
        #expect(ShellProvider.handoffCaps(sizes, ended: ["a", "b"], endedBytes: 10, budget: 150) == ["a": 10, "b": 10])
        #expect(ShellProvider.handoffCaps(sizes, ended: ["a", "b"], endedBytes: 10, budget: 60) == ["a": 10, "b": 10, "c": 40])
        #expect(ShellProvider.handoffCaps(sizes, ended: ["a", "b"], endedBytes: 10, budget: 15) == ["a": 5, "b": 5, "c": 5])
        let provider = makeProvider(handoffBudget: 4096)
        let first = try await run(provider, "printf '\\033[?2004h'; \(Self.flood)")
        let second = try await run(provider, Self.flood)
        let kept = try await provider.outputTail(first.id, maxBytes: 1 << 20).bytes
        let state = await provider.prepareHandoff()
        let carried = try #require(state.terminals.first { $0.info.id == first.id })
        #expect(state.terminals.map(\.scrollback.count).reduce(0, +) <= 4096)
        #expect(carried.scrollback.count <= 2048 && kept.suffix(carried.scrollback.count) == carried.scrollback && carried.trimmed)
        #expect(carried.outputOffset == UInt64(first.output.count))
        #expect(carried.modes?.restore == tracked(first.output.prefix(first.output.count - carried.scrollback.count)).restore)
        await provider.cancelHandoff()
        #expect(try await provider.outputTail(first.id, maxBytes: 1 << 20).bytes == kept)
        for id in [first.id, second.id] { try await provider.terminate(id, by: client) }
    }

    @Test func theDefaultKeepsFourMiBAndAConfigurationUpToSixteen() async throws {
        #expect(ShellProvider.Configuration(shell: "/bin/sh", loginShell: false, environment: [:], homeDirectory: "/").scrollbackLimit == 4 << 20)
        #expect(makeProvider(scrollback: 64 << 20).outputKeptBytes == 16 << 20)
        #expect(makeProvider(scrollback: 0).outputKeptBytes == 1)
        let provider = makeProvider(scrollback: 4 << 20)
        #expect(provider.outputKeptBytes == 4 << 20)
        let (id, output) = try await run(provider, "printf '\\033[?2004h'; head -c 2000000 /dev/zero | tr '\\000' a; echo; \(Self.flood)")
        let attachment = try await provider.attach(id, role: .observer, for: client)
        #expect(attachment.replay == output && attachment.replayRestore.isEmpty)
        await attachment.detach()
        try await provider.terminate(id, by: client)
    }

    // MARK: - Input progress

    static let start = "\u{1b}[200~"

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

    /// Echoes its input once it prints `R` and a byte arrives on `gate`, so input piles up until then.
    func gatedEcho(_ provider: ShellProvider, gate: String) async throws -> String {
        let created = try await provider.createLocal(
            LocalCreateRequest(arguments: ["/bin/sh", "-c", "stty raw -echo; printf R; head -c 1 '\(gate)' >/dev/null; exec cat"]),
            for: client)
        return created.terminal.id
    }

    func progress(_ provider: ShellProvider, _ id: String, as client: ClientIdentity, role: TerminalRole = .controller)
        async throws -> (InputProgress?, any TerminalAttachment) {
        let attachment = try await provider.attach(id, role: role, for: client)
        #expect(attachment.inputProgress.map(StreamFrame.inputProgress) == BelfryServer.openingFrames(for: attachment).last
            || attachment.inputProgress == nil)
        return (attachment.inputProgress, attachment)
    }

    /// Sends seq 1 (written at once) and seqs 2...9 of 32 KiB each, more than the PTY takes while
    /// the program doesn't read, then drops the stream. Returns every byte sent.
    func sendThenDrop(_ attachment: any TerminalAttachment) async throws -> Data {
        let seen = Seen()
        if !attachment.replay.contains(UInt8(ascii: "R")) {
            try await read(attachment, into: seen) { $0.bytes.contains(UInt8(ascii: "R")) }
        }
        var sent = Data("a".utf8)
        await attachment.receive(.sequencedInput(seq: 1, sent))
        try await read(attachment, into: seen) { $0.frames.contains(.inputAck(seq: 1)) }
        for seq in UInt64(2)...9 {
            let bytes = Data((0..<(32 << 10)).map { UInt8(($0 + Int(seq)) % 251) })
            sent.append(bytes)
            await attachment.receive(.sequencedInput(seq: seq, bytes))
        }
        await attachment.detach()
        return sent
    }

    @Test func aControllerLearnsWhichOfItsInputWasWrittenAfterADrop() async throws {
        let provider = makeProvider()
        let fifo = try makeFIFO()
        defer { unlink(fifo) }
        let id = try await gatedEcho(provider, gate: fifo)
        let (first, attachment) = try await progress(provider, id, as: client)
        #expect(first == InputProgress())
        let sent = try await sendThenDrop(attachment)

        let (afterDrop, again) = try await progress(provider, id, as: client)
        let written = try #require(afterDrop?.written)
        #expect(written >= 1 && written < 9 && afterDrop?.accepted == 9)
        let (other, otherAttachment) = try await progress(provider, id, as: .local("other"))
        #expect(other == InputProgress())
        let (observed, observer) = try await progress(provider, id, as: client, role: .observer)
        #expect(observed == nil)
        await observer.detach()
        await otherAttachment.detach()
        await again.detach()

        let watcher = try await provider.attach(id, role: .observer, for: client)
        try releaseGate(fifo)
        let seen = Seen()
        let total = sent.count
        try await read(watcher, into: seen) { $0.bytes.count >= total }
        #expect(seen.bytes == sent)
        let (done, last) = try await progress(provider, id, as: client)
        #expect(done == InputProgress(written: 9, accepted: 9))
        await last.detach()
        await watcher.detach()
        try await provider.terminate(id, by: client)
    }

    @Test func theProgressAndInputInFlightSurviveAHandoff() async throws {
        let provider = makeProvider()
        let fifo = try makeFIFO()
        defer { unlink(fifo) }
        let id = try await gatedEcho(provider, gate: fifo)
        let attachment = try await provider.attach(id, role: .controller, for: client)
        let sent = try await sendThenDrop(attachment)
        var state = await provider.prepareHandoff()
        let marks = try #require(state.terminals.first?.unwrittenMarks)
        #expect(marks.last == ShellProvider.HandoffState.UnwrittenMark(client: "local:test", seq: 9, end: state.terminals[0].unwrittenInput?.count ?? 0))
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        state = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try encoder.encode(state))
        let fd = try #require(state.terminals[0].masterFD)
        state.terminals[0].masterFD = dup(fd)

        let next = makeProvider()
        #expect(await next.adopt(state).running == [id])
        let (adopted, held) = try await progress(next, id, as: client)
        #expect(adopted?.accepted == 9 && (adopted?.written ?? 0) < 9)
        await held.detach()
        let watcher = try await next.attach(id, role: .observer, for: client)
        try releaseGate(fifo)
        let seen = Seen()
        let total = sent.count
        try await read(watcher, into: seen) { $0.bytes.count >= total }
        #expect(seen.bytes == sent)
        let (done, last) = try await progress(next, id, as: client)
        #expect(done == InputProgress(written: 9, accepted: 9))
        await last.detach()
        await watcher.detach()
        try await next.terminate(id, by: client)
        await provider.cancelHandoff()
    }
}
