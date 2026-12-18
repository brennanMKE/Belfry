// ObserverCapTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Synchronization
import Testing

/// Issue 0154: the observer cap holds for takeovers and for concurrent observer requests.
@Suite(.timeLimit(.minutes(1)))
struct ObserverCapTests {
    final class Reader {
        private var iterator: AsyncStream<StreamFrame>.AsyncIterator

        init(_ attachment: any TerminalAttachment) {
            iterator = attachment.frames.makeAsyncIterator()
        }

        /// Frames until the stream finishes.
        func rest() async -> [StreamFrame] {
            var frames: [StreamFrame] = []
            while let frame = await iterator.next() { frames.append(frame) }
            return frames
        }

        /// Output until it contains `text`; false when the stream finishes first.
        func output(containing text: String) async -> Bool {
            var output = ""
            while let frame = await iterator.next() {
                guard case .output(let bytes) = frame else { continue }
                output += String(decoding: bytes, as: UTF8.self)
                if output.contains(text) { return true }
            }
            return false
        }

        /// The next `.output` or `.role` frame, or nil when the stream finishes.
        func nextOutputOrRole() async -> StreamFrame? {
            while let frame = await iterator.next() {
                switch frame {
                case .output, .role: return frame
                default: continue
                }
            }
            return nil
        }
    }

    func makeShellProvider() -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200)))
    }

    func tier(_ provider: any PTYProvider, observers: Int) -> LocalTier {
        LocalTier(provider: provider, limiter: TerminalLimiter(limits: makeLimits(observers: observers)))
    }

    @Test func theWireValuesArePinned() {
        #expect(BelfryCloseReason.displaced == "control taken; the terminal has no room for another observer")
        #expect(BelfryCloseCode.displaced == 4004)
        #expect(BelfryStreamEnd(closeCode: 1005, closeReason: Data([0x0F, 0xA4]) + Data("x".utf8)) == .closed(code: 4004, reason: "x"))
        #expect(BelfryStreamEnd(closeCode: 1005, closeReason: Data([0x0F, 0xA4]))?.shouldReconnect == false)
        #expect(PTYProviderError.tooManyObservers("t1", max: 8) == .conflict("terminal t1 already has 8 observers"))
    }

    @Test func aTakeoverAtTheCapDetachesTheDisplacedController() async throws {
        let provider = makeShellProvider()
        let tier = tier(provider, observers: 1)
        let created = try await provider.create(CreateTerminalRequest(command: "cat"), for: .local("batty"))
        let id = created.terminal.id
        let first = try await tier.attach(id, role: .controller, for: .local("batty"), secret: nil)
        let observer = try await tier.attach(id, role: .observer, for: .local("kolo"), secret: nil)
        let second = try await tier.attach(id, role: .controller, for: .local("web"), secret: nil)

        let info = try #require(await provider.terminals().first { $0.id == id })
        try #require(info.observerCount == 1)
        #expect(info.controller == "web")
        #expect(await Reader(first).rest().last == .error(BelfryCloseReason.displaced))
        #expect(await observer.role == .observer)
        #expect(await second.role == .controller)

        await second.receive(.input(Data("hello\n".utf8)))
        #expect(await Reader(observer).output(containing: "hello"))
        #expect(await Reader(second).output(containing: "hello"))
        await first.detach()
        #expect(await provider.terminals().first { $0.id == id }?.observerCount == 1)
        try await provider.terminate(id, by: .local("batty"))
    }

    @Test func repeatedTakeoversDemoteWhileThereIsRoomThenDetach() async throws {
        let provider = EchoProvider()
        let tier = tier(provider, observers: 1)
        let id = try await provider.create(CreateTerminalRequest(), for: .local("batty")).id
        let a = try await tier.attach(id, role: .controller, for: .local("a"), secret: nil)
        let readA = Reader(a)
        let b = try await tier.attach(id, role: .controller, for: .local("b"), secret: nil)
        #expect(await readA.nextOutputOrRole() == .role(.observer))
        try #require(await provider.info(id)?.observerCount == 1)

        var displaced: [any TerminalAttachment] = [b]
        var current = b
        for name in ["c", "d", "e"] {
            current = try await tier.attach(id, role: .controller, for: .local(name), secret: nil)
            let info = try #require(await provider.info(id))
            try #require(info.observerCount == 1)
            #expect(info.controller == name)
            displaced.append(current)
        }
        displaced.removeLast()
        for attachment in displaced {
            #expect(await Reader(attachment).rest() == [.error(BelfryCloseReason.displaced)])
        }

        await current.receive(.input(Data("hi".utf8)))
        #expect(await readA.nextOutputOrRole() == .output(Data("hi".utf8)))
        #expect(await Reader(current).nextOutputOrRole() == .output(Data("hi".utf8)))
        #expect(await a.role == .observer)
    }

    @Test func twoObserversRacingForOneSlotGetOneAttachment() async throws {
        let provider = EchoProvider()
        let tier = tier(provider, observers: 1)
        let id = try await provider.create(CreateTerminalRequest(), for: .local("batty")).id
        let refusal = PTYProviderError.conflict("terminal \(id) already has 1 observers")
        let inner = Mutex<Result<String, PTYProviderError>?>(nil)
        // The other request runs whole while this one is between its admission check and its attach.
        await provider.runBeforeNextAttach {
            do {
                let attachment = try await tier.attach(id, role: .observer, for: .local("kolo"), secret: nil)
                let role = await attachment.role
                inner.withLock { $0 = .success(role.rawValue) }
            } catch let error as PTYProviderError {
                inner.withLock { $0 = .failure(error) }
            } catch {
                inner.withLock { $0 = .failure(.conflict("\(error)")) }
            }
        }
        await #expect(throws: refusal) {
            _ = try await tier.attach(id, role: .observer, for: .local("web"), secret: nil)
        }
        #expect(inner.withLock { $0 } == .success("observer"))
        #expect(await provider.info(id)?.observerCount == 1)
    }

    @Test func concurrentObserverRequestsTakeOneSlot() async throws {
        let provider = makeShellProvider()
        let tier = tier(provider, observers: 1)
        let id = try await provider.create(CreateTerminalRequest(command: "cat"), for: .local("batty")).terminal.id
        let outcomes = await withTaskGroup(of: PTYProviderError?.self) { group in
            for index in 0..<8 {
                group.addTask {
                    do {
                        _ = try await tier.attach(id, role: .observer, for: .local("o\(index)"), secret: nil)
                        return nil
                    } catch let error as PTYProviderError {
                        return error
                    } catch {
                        return .conflict("\(error)")
                    }
                }
            }
            return await group.reduce(into: [PTYProviderError?]()) { $0.append($1) }
        }
        #expect(outcomes.count { $0 == nil } == 1)
        #expect(outcomes.compactMap { $0 } == Array(repeating: .conflict("terminal \(id) already has 1 observers"), count: 7))
        #expect(await provider.terminals().first { $0.id == id }?.observerCount == 1)
        try await provider.terminate(id, by: .local("batty"))
    }

    // MARK: - Over the TLS API

    func untilReplayEnd(_ reader: FrameReader) async throws {
        while try await reader.next() != .replayEnd {}
    }

    @Test func aTakeoverOverTheWireClosesTheDisplacedStreamWith4004() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let provider = EchoProvider()
        try await LoopbackServer.with(pairedClients: [book], limits: makeLimits(observers: 1), provider: provider) { server in
            let client = server.client(book)
            let id = try await client.create(CreateTerminalRequest()).id
            let first = FrameReader(client.stream(id, role: .controller))
            try await untilReplayEnd(first)
            let observerStream = client.stream(id, role: .observer)
            let observer = FrameReader(observerStream)
            try await untilReplayEnd(observer)
            let secondStream = client.stream(id, role: .controller)
            let second = FrameReader(secondStream)
            try await untilReplayEnd(second)

            var ended: StreamFrame?
            while ended == nil {
                switch try await first.next() {
                case .error(let message): ended = .error(message)
                case .role(let role): ended = .role(role)
                default: continue
                }
            }
            #expect(ended == .error(BelfryCloseReason.displaced))
            if ended == .error(BelfryCloseReason.displaced) {
                await #expect(throws: BelfryStreamEnd.closed(code: BelfryCloseCode.displaced, reason: BelfryCloseReason.displaced)) { _ = try await first.next() }
            }
            #expect(await provider.info(id)?.observerCount == 1)

            try await secondStream.send(.input(Data("hi".utf8)))
            while try await observer.next() != .output(Data("hi".utf8)) {}
            while try await second.next() != .output(Data("hi".utf8)) {}
            observerStream.close()
            secondStream.close()
        }
    }

    @Test func aRacingObserverOverTheWireIsRefusedWithTheCapError() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let provider = EchoProvider()
        try await LoopbackServer.with(pairedClients: [book], limits: makeLimits(observers: 1), provider: provider) { server in
            let client = server.client(book)
            let id = try await client.create(CreateTerminalRequest()).id
            let inner = Mutex<BelfryStream?>(nil)
            await provider.runBeforeNextAttach {
                let stream = client.stream(id, role: .observer)
                inner.withLock { $0 = stream }
                var frames = stream.frames.makeAsyncIterator()
                while let frame = try? await frames.next(), frame != .replayEnd {}
            }
            let late = FrameReader(client.stream(id, role: .observer))
            #expect(try await late.next() == .error("terminal \(id) already has 1 observers"))
            await #expect(throws: BelfryStreamEnd.policy(reason: "terminal \(id) already has 1 observers")) { _ = try await late.next() }
            #expect(await provider.info(id)?.observerCount == 1)
            inner.withLock { $0 }?.close()
        }
    }
}
#endif
