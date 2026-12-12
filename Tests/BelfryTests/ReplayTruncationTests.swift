// ReplayTruncationTests.swift

#if os(macOS)
@testable import BelfryCLIKit
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import HTTPCore
import Testing

/// Issue 0086: `since` on `/v1/stream` makes the stream open with a `.replayPosition`, so a
/// reattaching client can tell a complete replay from one that lost output.
@Suite(.timeLimit(.minutes(1)))
struct ReplayTruncationTests {
    let book = ClientIdentity(deviceName: "book", keyHash: "b00c")

    func bytes(_ text: String) -> Data { Data(text.utf8) }

    @Test func theWireShapeIsPinned() throws {
        #expect(BelfryPaths.since == "since" && BelfryPaths.resume == "resume")
        #expect(ServerCapability.streamReplayTruncation == "stream.replayTruncation")
        #expect(DataCapability(ServerCapability.streamReplayTruncation) == nil)
        let position = ReplayPosition(start: 3, end: 11, truncated: true, droppedBytes: 2)
        let encoded = StreamFrame.replayPosition(position).encoded()
        #expect(encoded.first == 15)
        let object = try #require(JSONSerialization.jsonObject(with: encoded.dropFirst()) as? [String: Any])
        #expect(Set(object.keys) == ["start", "end", "truncated", "droppedBytes"])
        #expect(object["start"] as? Int == 3 && object["end"] as? Int == 11 && object["droppedBytes"] as? Int == 2)
        #expect(object["truncated"] as? Bool == true)
        #expect(try StreamFrame(decoding: encoded) == .replayPosition(position))
        #expect(throws: StreamFrame.DecodeError.malformed(15)) { try StreamFrame(decoding: Data([15]) + Data("{}".utf8)) }
        // replayEnd keeps its empty payload.
        #expect(StreamFrame.replayEnd.encoded() == Data([9]))
        #expect(StreamGate.isLiveServerFrame(.replayPosition(position)) == false)
        #expect(StreamReplayRequest(since: 7, resume: true).queryItems.map { "\($0.name)=\($0.value)" } == ["since=7", "resume=1"])
        #expect(StreamReplayRequest(since: 0).queryItems.map { "\($0.name)=\($0.value)" } == ["since=0"])
    }

    @Test func theQueryIsParsedStrictly() throws {
        #expect(try StreamReplayRequest.parse([:]) == nil)
        #expect(try StreamReplayRequest.parse(["resume": "0"]) == nil)
        #expect(try StreamReplayRequest.parse(["since": "0"]) == StreamReplayRequest(since: 0))
        #expect(try StreamReplayRequest.parse(["since": "007", "resume": "0"]) == StreamReplayRequest(since: 7))
        #expect(try StreamReplayRequest.parse(["since": "18446744073709551615", "resume": "1"])
            == StreamReplayRequest(since: .max, resume: true))
        for bad in ["", "-1", "+1", "1.0", "0x10", " 1", "1 ", "abc", "18446744073709551616"] {
            #expect(throws: StreamReplayRequest.Invalid(message: "since must be a byte offset")) {
                try StreamReplayRequest.parse(["since": bad])
            }
        }
        #expect(throws: StreamReplayRequest.Invalid(message: "resume needs since")) { try StreamReplayRequest.parse(["resume": "1"]) }
        #expect(throws: StreamReplayRequest.Invalid(message: "resume must be 1 or 0")) {
            try StreamReplayRequest.parse(["since": "1", "resume": "true"])
        }
        #expect(throws: PTYProviderError.refused(StreamRefusal(reason: "badReplayParams", message: "since must be a byte offset"))) {
            try BelfryServer.replayRequest(["since": "x"])
        }
    }

    /// The reasons are wire values: pinned as literals, not through the constants.
    @Test func refusalsCarryTheirReason() throws {
        #expect(StreamRefusalReason.sincePastEnd == "sincePastEnd")
        #expect(StreamRefusalReason.offsetsUnsupported == "offsetsUnsupported")
        #expect(StreamRefusalReason.badReplayParams == "badReplayParams")
        let refusal = StreamRefusal(reason: "sincePastEnd", message: "since 22 is past the terminal's output (21)")
        let encoded = StreamFrame.refusal(refusal).encoded()
        #expect(encoded.first == 16)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded.dropFirst()) as? [String: String])
        #expect(object == ["reason": "sincePastEnd", "message": "since 22 is past the terminal's output (21)"])
        #expect(try StreamFrame(decoding: encoded) == .refusal(refusal))
        #expect(throws: StreamFrame.DecodeError.malformed(16)) { try StreamFrame(decoding: Data([16]) + bytes("{}")) }
        #expect(!StreamGate.isLiveServerFrame(.refusal(refusal)))
        #expect(StreamGate.check(.refusal(refusal), role: .controller) == .refuse(.error("not a client frame")))

        // Over HTTP the text is unchanged; only offsetsUnsupported is a conflict.
        #expect(BelfryServer.message(for: BelfryServer.offsetsUnsupported) == "this server can't report output offsets")
        #expect(try BelfryServer.failure(BelfryServer.offsetsUnsupported).status.code == 409)
        #expect(try BelfryServer.failure(BelfryServer.sincePastEnd(3, 2)).status.code == 400)
        #expect(BelfryServer.message(for: BelfryServer.sincePastEnd(3, 2)) == "since 3 is past the terminal's output (2)")
    }

    @Test func positionsFollowTheBuffer() {
        // A buffer of 8 bytes ending at 21 starts at 13.
        #expect(StreamReplayRequest(since: 13).position(buffered: 8, end: 21)
            == ReplayPosition(start: 13, end: 21, truncated: false, droppedBytes: 0))
        #expect(StreamReplayRequest(since: 15).position(buffered: 8, end: 21)
            == ReplayPosition(start: 13, end: 21, truncated: false, droppedBytes: 0))
        #expect(StreamReplayRequest(since: 15, resume: true).position(buffered: 8, end: 21)
            == ReplayPosition(start: 15, end: 21, truncated: false, droppedBytes: 0))
        #expect(StreamReplayRequest(since: 21, resume: true).position(buffered: 8, end: 21)
            == ReplayPosition(start: 21, end: 21, truncated: false, droppedBytes: 0))
        #expect(StreamReplayRequest(since: 10).position(buffered: 8, end: 21)
            == ReplayPosition(start: 13, end: 21, truncated: true, droppedBytes: 3))
        #expect(StreamReplayRequest(since: 10, resume: true).position(buffered: 8, end: 21)
            == ReplayPosition(start: 13, end: 21, truncated: true, droppedBytes: 3))
        #expect(StreamReplayRequest(since: 0).position(buffered: 0, end: 0)
            == ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))
    }

    @Test func theCursorCountsReplayAndOutput() {
        var cursor = StreamOutputCursor()
        cursor.track(.output(bytes("ignored before a position")))
        #expect(cursor.offset == nil && cursor.replayPosition == nil)
        let position = ReplayPosition(start: 4, end: 9, truncated: false, droppedBytes: 0)
        for frame: StreamFrame in [.replayPosition(position), .replay(bytes("abcde")), .replayEnd, .geometry(TerminalGrid(columns: 80, rows: 24))] {
            cursor.track(frame)
        }
        #expect(cursor.offset == 9 && cursor.replayPosition == position)
        cursor.track(.output(bytes("xyz")))
        cursor.track(.metadata(TerminalMetadata(title: "t")))
        #expect(cursor.offset == 12)
    }

    /// Without `since` there is no position frame: geometry, replay, replayEnd, geometry, byte for byte.
    @Test func withoutSinceThereIsNoPosition() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(columns: 80, rows: 24), for: book)
        await provider.print(bytes("hello"), to: created.id)
        let attachment = try await provider.attach(created.id, role: .observer, for: book)
        let geometry = Data([4, 0, 80, 0, 24, 0, 0, 0, 0])
        let expected = [geometry, Data([8]) + bytes("hello"), Data([9]), geometry]
        #expect(BelfryServer.openingFrames(for: attachment).map { $0.encoded() } == expected)
        #expect(LocalTier.openingFrames(for: attachment).map { $0.encoded() } == expected)
    }

    @Test func aProviderWithoutOffsetsRefusesSince() async throws {
        let base = EchoProvider()
        let provider = ForgetfulProvider(base: base)
        let created = try await base.create(CreateTerminalRequest(), for: .local("batty"))
        #expect(!provider.tracksOutputOffsets)
        #expect(await provider.outputOffset(of: created.id) == nil)
        await #expect(throws: PTYProviderError.refused(StreamRefusal(reason: "offsetsUnsupported", message: "this server can't report output offsets"))) {
            _ = try await LocalTier(provider: provider).attach(created.id, role: .observer, replay: StreamReplayRequest(since: 0),
                                                               for: .local("batty"), secret: nil)
        }
        #expect(await base.info(created.id)?.observerCount == 0)
    }

    /// Through the local tier in process: positions, resume, truncation and a refused `since`.
    @Test func theLocalTierReportsPositions() async throws {
        let provider = EchoProvider(scrollbackLimit: 8)
        let tier = LocalTier(provider: provider)
        let batty = ClientIdentity.local("batty")
        let created = try await provider.create(CreateTerminalRequest(), for: batty)
        await provider.print(bytes("helloabc"), to: created.id)
        let first = try await tier.attach(created.id, role: .controller, replay: StreamReplayRequest(since: 0), for: batty, secret: nil)
        #expect(LocalTier.openingFrames(for: first, replay: StreamReplayRequest(since: 0)).prefix(4)
            == [.replayPosition(ReplayPosition(start: 0, end: 8, truncated: false, droppedBytes: 0)), .geometry(first.grid),
                .replay(bytes("helloabc")), .replayEnd])
        await first.detach()

        await provider.print(bytes("defgh"), to: created.id)
        let resumed = StreamReplayRequest(since: 8, resume: true)
        let second = try await tier.attach(created.id, role: .controller, replay: resumed, for: batty, secret: nil)
        #expect(LocalTier.openingFrames(for: second, replay: resumed).prefix(4)
            == [.replayPosition(ReplayPosition(start: 8, end: 13, truncated: false, droppedBytes: 0)), .geometry(second.grid),
                .replay(bytes("defgh")), .replayEnd])
        await second.detach()

        let stale = StreamReplayRequest(since: 2, resume: true)
        let third = try await tier.attach(created.id, role: .controller, replay: stale, for: batty, secret: nil)
        #expect(LocalTier.openingFrames(for: third, replay: stale).prefix(4)
            == [.replayPosition(ReplayPosition(start: 5, end: 13, truncated: true, droppedBytes: 3)), .geometry(third.grid),
                .replay(bytes("abcdefgh")), .replayEnd])

        // A since past the output is refused before attaching: the controller keeps control.
        await #expect(throws: PTYProviderError.refused(StreamRefusal(reason: "sincePastEnd", message: "since 14 is past the terminal's output (13)"))) {
            _ = try await tier.attach(created.id, role: .controller, replay: StreamReplayRequest(since: 14), for: batty, secret: nil)
        }
        #expect(await third.role == .controller)
        var frames = third.frames.makeAsyncIterator()
        await third.receive(.input(bytes("z")))
        #expect(await frames.next() == .output(bytes("z")))
    }

    /// Mutual TLS: the offset at replay end, live output advancing it, resume, truncation with
    /// the right `droppedBytes`, and the refusals.
    @Test func overTheWire() async throws {
        let bookIdentity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [bookIdentity], provider: EchoProvider(scrollbackLimit: 8)) { server in
            let client = server.client(bookIdentity)
            #expect(try await client.info().offers(ServerCapability.streamReplayTruncation))
            let created = try await client.create(CreateTerminalRequest())
            await server.provider.print(bytes("hello"), to: created.id)

            // A first attach with since=0: everything is there.
            let first = client.stream(created.id, role: .controller, replay: StreamReplayRequest(since: 0))
            let firstFrames = FrameReader(first)
            #expect(try await firstFrames.next() == .replayPosition(ReplayPosition(start: 0, end: 5, truncated: false, droppedBytes: 0)))
            #expect(try await firstFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await firstFrames.next() == .replay(bytes("hello")))
            #expect(try await firstFrames.next() == .replayEnd)
            _ = try await firstFrames.next()
            #expect(first.outputOffset == 5)
            await server.provider.print(bytes("abc"), to: created.id)
            #expect(try await firstFrames.next() == .output(bytes("abc")))
            #expect(first.outputOffset == 8 && first.replayPosition?.end == 5)
            let lastSeen = try #require(first.outputOffset)
            first.close()

            // While away, 3 bytes: still buffered. Resume replays just those.
            await server.provider.print(bytes("def"), to: created.id)
            let resumed = client.stream(created.id, role: .controller, replay: StreamReplayRequest(since: lastSeen, resume: true))
            let resumedFrames = FrameReader(resumed)
            #expect(try await resumedFrames.next() == .replayPosition(ReplayPosition(start: 8, end: 11, truncated: false, droppedBytes: 0)))
            #expect(try await resumedFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await resumedFrames.next() == .replay(bytes("def")))
            #expect(try await resumedFrames.next() == .replayEnd)
            #expect(resumed.outputOffset == 11)

            // Without resume, the whole buffer, still not truncated.
            let full = FrameReader(client.stream(created.id, role: .observer, replay: StreamReplayRequest(since: lastSeen)))
            #expect(try await full.next() == .replayPosition(ReplayPosition(start: 3, end: 11, truncated: false, droppedBytes: 0)))
            #expect(try await full.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await full.next() == .replay(bytes("loabcdef")))

            // More than the buffer while away from offset 11: 2 bytes dropped.
            await server.provider.print(bytes("0123456789"), to: created.id)
            let late = FrameReader(client.stream(created.id, role: .observer, replay: StreamReplayRequest(since: 11, resume: true)))
            #expect(try await late.next() == .replayPosition(ReplayPosition(start: 13, end: 21, truncated: true, droppedBytes: 2)))
            #expect(try await late.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await late.next() == .replay(bytes("23456789")))
            #expect(try await late.next() == .replayEnd)

            // Past the output: an error frame and 1008, before attaching, so control stays put.
            let ahead = FrameReader(client.stream(created.id, role: .controller, replay: StreamReplayRequest(since: 22)))
            let message = "since 22 is past the terminal's output (21)"
            #expect(try await ahead.next() == .refusal(StreamRefusal(reason: "sincePastEnd", message: message)))
            #expect(try await ahead.next() == .error(message))
            await #expect(throws: BelfryStreamEnd.policy(reason: message)) { _ = try await ahead.next() }
            #expect(try await resumedFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await resumedFrames.next() == .output(bytes("0123456789")))
            #expect(resumed.outputOffset == 21)

            // Without since: no position frame and no offset.
            let plain = client.stream(created.id, role: .observer)
            let plainFrames = FrameReader(plain)
            #expect(try await plainFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await plainFrames.next() == .replay(bytes("23456789")))
            #expect(try await plainFrames.next() == .replayEnd)
            #expect(plain.replayPosition == nil && plain.outputOffset == nil)
        }
    }

    /// The local socket takes the same items, and refuses a bad one with an error frame.
    @Test func overTheLocalSocket() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let created = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        await provider.print(bytes("hi"), to: created.id)
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        let stream = try await client.attach(created.id, role: .observer, replay: StreamReplayRequest(since: 1, resume: true), secret: nil)
        var frames = stream.frames.makeAsyncIterator()
        #expect(try await frames.next() == .replayPosition(ReplayPosition(start: 1, end: 2, truncated: false, droppedBytes: 0)))
        #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
        #expect(try await frames.next() == .replay(bytes("i")))
        #expect(try await frames.next() == .replayEnd)
        await stream.close()

        var headers = HTTPFields()
        headers.append(name: BelfryHeaders.client, value: "batty")
        for (query, message) in [("since=abc", "since must be a byte offset"), ("resume=1", "resume needs since"),
                                 ("since=3", "since 3 is past the terminal's output (2)")] {
            await #expect(throws: LocalTierError.refused(message)) {
                _ = try await SocketStream.open(socketPath: server.path, path: "\(BelfryPaths.stream)?terminal=\(created.id)&role=observer&\(query)",
                                                headers: headers, serverUID: getuid(), id: created.id)
            }
        }
        try await server.stop()
    }

    /// A real PTY: the offset the stream reports matches the provider's, resume needs nothing
    /// replayed, and output past the scrollback limit is reported as dropped.
    @Test func theShellProviderCountsRealOutput() async throws {
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                                          environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                          homeDirectory: NSTemporaryDirectory(), scrollbackLimit: 64,
                                                          terminateGrace: .milliseconds(200)))
        #expect(provider.tracksOutputOffsets)
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: book)
        let since = StreamReplayRequest(since: 0)
        let watcher = try await provider.attach(info.id, role: .controller, for: book)
        var cursor = StreamOutputCursor()
        BelfryServer.openingFrames(for: watcher, replay: since).forEach { cursor.track($0) }
        var live = watcher.frames.makeAsyncIterator()
        func read(until done: (String) -> Bool) async -> String {
            var text = ""
            while let frame = await live.next() {
                cursor.track(frame)
                if case .output(let bytes) = frame { text += String(decoding: bytes, as: UTF8.self) }
                if done(text) { break }
            }
            return text
        }

        await watcher.receive(.input(bytes("hello\n")))
        _ = await read { $0.components(separatedBy: "hello\r\n").count == 3 }
        let lastSeen = try #require(cursor.offset)
        #expect(await provider.outputOffset(of: info.id) == lastSeen)
        let resumed = StreamReplayRequest(since: lastSeen, resume: true)
        let quick = try await provider.attach(info.id, role: .observer, for: book)
        #expect(BelfryServer.openingFrames(for: quick, replay: resumed).prefix(3)
            == [.replayPosition(ReplayPosition(start: lastSeen, end: lastSeen, truncated: false, droppedBytes: 0)), .geometry(quick.grid),
                .replayEnd])
        await quick.detach()

        // 404 bytes (the echo and cat's copy) against a 64-byte buffer.
        await watcher.receive(.input(Data(repeating: UInt8(ascii: "a"), count: 200) + bytes("\n")))
        _ = await read { text in text.filter { $0 == "a" }.count == 400 && text.hasSuffix("\r\n") }
        let end = try #require(cursor.offset)
        #expect(end == lastSeen + 404)
        let late = try await provider.attach(info.id, role: .observer, for: book)
        let frames = BelfryServer.openingFrames(for: late, replay: resumed)
        #expect(frames.first == .replayPosition(ReplayPosition(start: end - 64, end: end, truncated: true,
                                                               droppedBytes: end - 64 - lastSeen)))
        #expect(frames.dropFirst().first == .geometry(late.grid))
        #expect(frames.dropFirst(2).first == .replay(Data(repeating: UInt8(ascii: "a"), count: 62) + bytes("\r\n")))
        await late.detach()
        try await provider.terminate(info.id, by: book)
    }

    /// The offset travels in the hand-off state; a state from an older image counts from its scrollback.
    @Test func theOffsetSurvivesAHandoff() async throws {
        let handoff = ShellProviderHandoffTests()
        let client = ClientIdentity.local("test")
        let provider = ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                                          environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                                          homeDirectory: NSTemporaryDirectory(), scrollbackLimit: 4,
                                                          terminateGrace: .milliseconds(200)))
        let created = try await provider.createLocal(LocalCreateRequest(arguments: ["/bin/sh", "-c", "read x; echo done; exit 3"]),
                                                     for: client)
        let attachment = try await provider.attach(created.terminal.id, role: .controller, for: client)
        await attachment.receive(.input(bytes("\n")))
        _ = await handoff.output(attachment) { frame, _ in if case .exited = frame { true } else { false } }
        let offset = try #require(await provider.outputOffset(of: created.terminal.id))
        #expect(offset > 4)
        let state = await provider.prepareHandoff()
        #expect(state.terminals.first?.outputOffset == offset)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var decoded = try PropertyListDecoder().decode(ShellProvider.HandoffState.self, from: try encoder.encode(state))
        #expect(decoded.terminals.first?.outputOffset == offset)

        let restored = handoff.makeProvider()
        _ = await restored.adopt(decoded)
        #expect(await restored.outputOffset(of: created.terminal.id) == offset)

        decoded.terminals[0].outputOffset = nil
        let older = handoff.makeProvider()
        _ = await older.adopt(decoded)
        #expect(await older.outputOffset(of: created.terminal.id) == UInt64(decoded.terminals[0].scrollback.count))
        await provider.cancelHandoff()
    }
}
#endif
