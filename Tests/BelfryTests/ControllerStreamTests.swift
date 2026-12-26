// ControllerStreamTests.swift

#if os(macOS)
@testable import BelfryCLIKit
@testable import BelfryClient
@testable import BelfryRemoteCLI
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
import Foundation
import HTTPCore
import Testing

/// Issue 0243: a controller stream names itself (`stream=`), so two apps sharing one device key
/// can tell their own lost stream from the other's live one under `ifUncontrolled=1`.
@Suite(.timeLimit(.minutes(1)))
struct ControllerStreamTests {
    let book = ClientIdentity(deviceName: "book", keyHash: "b00c")
    let air = ClientIdentity(deviceName: "air", keyHash: "a1a1")
    let first = "0f0e0d0c-0b0a-4908-8706-050403020100"
    let second = "1f1e1d1c-1b1a-4918-9716-151413121110"

    func named(_ client: ClientIdentity, _ stream: String?, replaces: String? = nil) -> ClientIdentity {
        var named = client
        named.controllerStream = stream
        named.replacesStream = replaces
        return named
    }

    @Test func theWireShapeIsPinned() throws {
        #expect(ServerCapability.streamControllerStream == "stream.controllerStream")
        #expect(BelfryPaths.streamName == "stream")
        #expect(BelfryPaths.replaces == "replaces")
        #expect(ControllerStreamName.parse(first.uppercased()) == first)
        #expect(ControllerStreamName.parse(first) == first)
        #expect(ControllerStreamName.parse("batty") == nil)
        #expect(ControllerStreamName.parse("") == nil)
        #expect(ControllerStreamName.of(UUID(uuidString: first)!) == first)

        let control = StreamFrame.control(TerminalControl(controller: "book", controlledBy: .device(name: "book", keyHash: "b00c"),
                                                          controllerStream: first))
        let encoded = control.encoded()
        let object = try #require(try JSONSerialization.jsonObject(with: encoded.dropFirst()) as? [String: Any])
        #expect(object["controllerStream"] as? String == first)
        #expect(try StreamFrame(decoding: encoded) == control)
        #expect(StreamFrame.control(.uncontrolled).encoded() == Data([20]) + Data("{}".utf8))

        var info = TerminalInfo(id: "t", title: "t", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
        let bare = try #require(try JSONSerialization.jsonObject(with: BelfryJSON.encoder().encode(info)) as? [String: Any])
        #expect(bare["controllerStream"] == nil && bare["lastControllerStream"] == nil)
        info.controllerStream = first
        info.lastControllerStream = second
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: BelfryJSON.encoder().encode(info))
        #expect(decoded.controllerStream == first && decoded.lastControllerStream == second)
        let record = try BelfryJSON.decoder().decode(TerminalRecord.self, from: BelfryJSON.encoder().encode(TerminalRecord(info)))
        #expect(record.lastControllerStream == second)
    }

    @Test func theQueryIsParsedStrictly() throws {
        let plain = try BelfryServer.naming(book, [:], role: .controller)
        #expect(plain == book)
        let upper = try BelfryServer.naming(book, ["stream": first.uppercased(), "replaces": second], role: .controller)
        #expect(upper.controllerStream == first && upper.replacesStream == second)
        #expect(try BelfryServer.naming(book, ["stream": first], role: .observer) == book)
        #expect(throws: PTYProviderError.invalidRequest("stream must be a UUID")) {
            try BelfryServer.naming(book, ["stream": "batty"], role: .controller)
        }
        #expect(throws: PTYProviderError.invalidRequest("stream must be a UUID")) {
            try BelfryServer.naming(book, ["stream": "batty"], role: .observer)
        }
        #expect(throws: PTYProviderError.invalidRequest("replaces must be a UUID")) {
            try BelfryServer.naming(book, ["stream": first, "replaces": "x"], role: .controller)
        }
        #expect(throws: PTYProviderError.invalidRequest("replaces needs stream")) {
            try BelfryServer.naming(book, ["replaces": first], role: .controller)
        }
    }

    @Test func whoMayTakeControlFollowsTheTable() {
        var info = TerminalInfo(id: "t", title: "t", createdAt: Date(), columns: 80, rows: 24, controller: "book",
                                controlledBy: .device(name: "book", keyHash: "b00c"))
        // An unnamed holder: any stream of its key, as before.
        #expect(book.mayTakeControl(of: info))
        #expect(named(book, second).mayTakeControl(of: info))
        #expect(!named(air, first).mayTakeControl(of: info))
        info.controllerStream = first
        // An unnamed attach: as before.
        #expect(book.mayTakeControl(of: info))
        #expect(named(book, first).mayTakeControl(of: info))
        #expect(!named(book, second).mayTakeControl(of: info))
        #expect(named(book, second, replaces: first).mayTakeControl(of: info))
        #expect(!named(book, second, replaces: second).mayTakeControl(of: info))
        #expect(!named(air, first).mayTakeControl(of: info))
        info.controlledBy = .local(client: "batty")
        #expect(!named(.local("batty"), second).mayTakeControl(of: info))
        #expect(named(.local("batty"), first).mayTakeControl(of: info))
    }

    private func control(_ frames: inout AsyncStream<StreamFrame>.Iterator) async throws -> TerminalControl {
        while let frame = await frames.next() {
            if case .control(let control) = frame { return control }
        }
        throw LoopbackError.streamEnded
    }

    private func role(_ frames: inout AsyncStream<StreamFrame>.Iterator) async throws -> TerminalRole {
        while let frame = await frames.next() {
            if case .role(let role) = frame { return role }
        }
        throw LoopbackError.streamEnded
    }

    @Test func theShellProviderRefusesAnotherNamedStreamOfTheSameKey() async throws {
        let provider = ShellProviderTests().makeProvider()
        #expect(provider.namesControllerStreams)
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: book)
        let observer = try await provider.attach(info.id, role: .observer, for: .local("kolo"))
        var observed = observer.frames.makeAsyncIterator()
        let byBook = TerminalCreator.device(name: "book", keyHash: "b00c")

        let batty = try await provider.attach(info.id, role: .controller, ifUncontrolled: true, maxObservers: 8,
                                              for: named(book, first))
        var battyFrames = batty.frames.makeAsyncIterator()
        #expect(try await control(&observed) == TerminalControl(controller: "book", controlledBy: byBook, controllerStream: first))
        #expect(await provider.terminals().first { $0.id == info.id }?.controllerStream == first)

        await #expect(throws: PTYProviderError.controlled("terminal \(info.id) is controlled by another client")) {
            _ = try await provider.attach(info.id, role: .controller, ifUncontrolled: true, maxObservers: 8, for: named(book, second))
        }
        #expect(await batty.role == .controller)

        let beta = try await provider.attach(info.id, role: .controller, ifUncontrolled: true, maxObservers: 8,
                                             for: named(book, second, replaces: first))
        #expect(await beta.role == .controller)
        #expect(try await role(&battyFrames) == .observer)
        #expect(try await control(&observed) == TerminalControl(controller: "book", controlledBy: byBook, controllerStream: second))

        let again = try await provider.attach(info.id, role: .controller, ifUncontrolled: true, maxObservers: 8, for: named(book, second))
        #expect(await again.role == .controller)
        #expect(await beta.role == .observer)
        #expect(try await control(&observed) == TerminalControl(controller: "book", controlledBy: byBook, controllerStream: second))

        await again.detach()
        #expect(try await control(&observed) == .uncontrolled)
        let released = try #require(await provider.terminals().first { $0.id == info.id })
        #expect(released.controllerStream == nil && released.lastControllerStream == second && released.lastControlledBy == byBook)

        // An unnamed holder (a client from before the names) is taken, as before.
        let old = try await provider.attach(info.id, role: .controller, for: book)
        #expect(await provider.terminals().first { $0.id == info.id }?.controllerStream == nil)
        let taker = try await provider.attach(info.id, role: .controller, ifUncontrolled: true, maxObservers: 8, for: named(book, first))
        #expect(await taker.role == .controller)
        #expect(await old.role == .observer)
        // An unnamed attach takes a named holder of its key, as before.
        let unnamed = try await provider.attachIfUncontrolled(info.id, for: book)
        #expect(await unnamed.role == .controller)
        try await provider.terminate(info.id, by: book)
    }

    @Test func overTheWire() async throws {
        let bookIdentity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [bookIdentity]) { server in
            let battyClient = server.client(bookIdentity)
            let betaClient = server.client(bookIdentity)
            #expect(try await battyClient.info().offers(ServerCapability.streamControllerStream))
            let created = try await battyClient.create(CreateTerminalRequest())
            let one = UUID(uuidString: first)!, two = UUID(uuidString: second)!

            let batty = FrameReader(battyClient.stream(created.id, role: .controller, ifUncontrolled: true, stream: one))
            #expect(try await batty.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await batty.next() == .replayEnd)
            _ = try await batty.next()
            #expect(try await battyClient.terminals().first?.controllerStream == first)

            let refused = FrameReader(betaClient.stream(created.id, role: .controller, ifUncontrolled: true, stream: two))
            #expect(try await refused.next() == .error("terminal \(created.id) is controlled by another client"))
            await #expect(throws: BelfryStreamEnd.controlled(reason: BelfryCloseReason.controlled)) { _ = try await refused.next() }
            #expect(try await battyClient.terminals().first?.controllerStream == first)

            let bad = FrameReader(betaClient.stream(created.id, role: .observer, replaces: two))
            #expect(try await bad.next() == .error("replaces needs stream"))
            await #expect(throws: BelfryStreamEnd.policy(reason: "replaces needs stream")) { _ = try await bad.next() }

            let beta = FrameReader(betaClient.stream(created.id, role: .controller, ifUncontrolled: true, stream: two, replaces: one))
            #expect(try await beta.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await batty.next() == .role(.observer))
            #expect(try await battyClient.terminals().first?.controllerStream == second)
        }
    }

    @Test func theLocalTierRouteTakesTheNames() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let created = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        var headers = HTTPFields()
        headers.append(name: BelfryHeaders.client, value: "batty")
        func open(_ query: String) async throws -> any LocalTierStream {
            try await SocketStream.open(socketPath: server.path,
                                        path: "\(BelfryPaths.stream)?terminal=\(created.id)&role=controller&ifUncontrolled=1&\(query)",
                                        headers: headers, serverUID: getuid(), id: created.id)
        }
        let batty = try await open("stream=\(first.uppercased())")
        var frames = batty.frames.makeAsyncIterator()
        #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
        #expect(await provider.info(created.id)?.controllerStream == first)
        await #expect(throws: LocalTierError.refused("terminal \(created.id) is controlled by another client")) {
            _ = try await open("stream=\(second)")
        }
        await #expect(throws: LocalTierError.refused("stream must be a UUID")) { _ = try await open("stream=beta") }
        let beta = try await open("stream=\(second)&replaces=\(first)")
        var betaFrames = beta.frames.makeAsyncIterator()
        #expect(try await betaFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
        #expect(await provider.info(created.id)?.controllerStream == second)
        await beta.close()
        await batty.close()
        try await server.stop()
    }

    /// The CLI's controller attaches (`belfry send` on the local socket, `belfry control` and
    /// `attach` on a remote host) name their streams, a new UUID each time; observers don't.
    @Test func theCLINamesEachControllerAttach() async throws {
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider)
        let created = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        let client = UnixSocketLocalTierClient(socketPath: server.path, client: "batty")
        var names: [String] = []
        for _ in 0..<2 {
            let stream = try await client.attach(created.id, role: .controller, secret: nil)
            var frames = stream.frames.makeAsyncIterator()
            #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            let name = try #require(await provider.info(created.id)?.controllerStream)
            #expect(ControllerStreamName.parse(name) == name)
            names.append(name)
            await stream.close()
        }
        #expect(names[0] != names[1])
        let observer = try await client.attach(created.id, role: .observer, secret: nil)
        var frames = observer.frames.makeAsyncIterator()
        #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
        await observer.close()
        try await server.stop()

        #expect(TerminalSession.streamName(for: .controller) != nil)
        #expect(TerminalSession.streamName(for: .controller) != TerminalSession.streamName(for: .controller))
        #expect(TerminalSession.streamName(for: .observer) == nil)
    }
}
#endif
