// EndToEndTests.swift

#if os(macOS)
import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import HTTPCore
import NetworkTransport
import Testing

/// A BelfryServer on loopback with mutual TLS and real self-signed identities.
struct LoopbackServer {
    let port: UInt16
    /// The address the server reported it listens on.
    let address: String
    let serverIdentity: DeviceIdentity
    let provider: EchoProvider
    let server: BelfryServer
    let devices: InMemoryPairedDeviceStore
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>

    static func start(pairedClients: [DeviceIdentity], serverIdentity: DeviceIdentity? = nil,
                      permissions: DevicePermissions = .standard,
                      account: AccountBinding? = nil, limits: TerminalLimits = TerminalLimits(),
                      limiter: TerminalLimiter? = nil, host: String = "127.0.0.1", port: UInt16 = 0,
                      dataHub: DataHub? = nil, provider: EchoProvider? = nil, runs: Bool = false) async throws -> LoopbackServer {
        let serverIdentity = try serverIdentity ?? DeviceIdentity.ephemeral(name: "server")
        let devices = InMemoryPairedDeviceStore(pairedClients.enumerated().map { index, client in
            PairedDevice(pin: client.pin, name: index == 0 ? "client" : "client \(index + 1)", pairedAt: Date(),
                         permissions: permissions)
        })
        let provider = provider ?? EchoProvider()
        let limiter = limiter ?? (runs ? TerminalLimiter(limits: limits) : nil)
        let runStore = try limiter.flatMap { runs ? try RunStore(url: nil, provider: provider, limiter: $0) : nil }
        let server = BelfryServer(
            configuration: try .init(host: host, port: port,
                                 identity: serverIdentity,
                                 info: ServerInfo(name: "loopback", serverVersion: "test", keyHash: serverIdentity.pin.hex),
                                 limits: limits),
            provider: provider, devices: devices, pairing: nil, account: account, limiter: limiter, dataHub: dataHub,
            runs: runStore)
        let (listening, listeningContinuation) = AsyncStream<[String]>.makeStream()
        let (stopSignal, stop) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { listeningContinuation.finish() }
            try await server.run(onListening: { listeningContinuation.yield($0) }) {
                for await _ in stopSignal { return }
            }
        }
        var iterator = listening.makeAsyncIterator()
        guard let addresses = await iterator.next() else {
            try await task.value
            throw LoopbackError.notListening
        }
        guard let address = addresses.first,
              let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
            task.cancel()
            throw LoopbackError.notListening
        }
        return LoopbackServer(port: port, address: address, serverIdentity: serverIdentity, provider: provider, server: server,
                              devices: devices, stop: stop, task: task)
    }

    /// Runs `body` against a fresh server and always shuts it down.
    static func with(pairedClients: [DeviceIdentity], serverIdentity: DeviceIdentity? = nil,
                     permissions: DevicePermissions = .standard, account: AccountBinding? = nil,
                     limits: TerminalLimits = TerminalLimits(), limiter: TerminalLimiter? = nil,
                     host: String = "127.0.0.1", dataHub: DataHub? = nil, provider: EchoProvider? = nil, runs: Bool = false,
                     _ body: (LoopbackServer) async throws -> Void) async throws {
        let server = try await start(pairedClients: pairedClients, serverIdentity: serverIdentity, permissions: permissions,
                                     account: account, limits: limits, limiter: limiter, host: host, dataHub: dataHub,
                                     provider: provider, runs: runs)
        do {
            try await body(server)
            try await server.shutdown()
        } catch {
            try? await server.shutdown()
            throw error
        }
    }

    var url: URL { URL(string: "https://127.0.0.1:\(port)")! }

    func client(_ identity: DeviceIdentity?, pin: KeyPin? = nil, token: BelfryTokenProvider? = nil) -> BelfryClient {
        BelfryClient(baseURL: url, serverPin: pin ?? serverIdentity.pin, identity: identity?.secIdentity, token: token)
    }

    func shutdown() async throws {
        stop.yield()
        stop.finish()
        try await task.value
    }
}

/// Reads one stream's frames in order.
final class FrameReader {
    private var iterator: AsyncThrowingStream<StreamFrame, any Error>.AsyncIterator

    init(_ stream: BelfryStream) {
        iterator = stream.frames.makeAsyncIterator()
    }

    func next() async throws -> StreamFrame {
        guard let frame = try await iterator.next() else { throw LoopbackError.streamEnded }
        return frame
    }
}

@Suite(.timeLimit(.minutes(1))) struct EndToEndTests {
    @Test func identityIsSelfSignedP256WithStablePin() throws {
        let identity = try DeviceIdentity.ephemeral(name: "mac")
        #expect(try KeyPin(certificateDER: identity.certificateDER) == identity.pin)
        let again = try DeviceIdentity(privateKey: identity.privateKey, name: "renamed")
        #expect(again.pin == identity.pin)
        #expect(again.certificateDER != identity.certificateDER)
    }

    @Test func connectionPinIsTheLeafClientCertificatesKey() throws {
        let identity = try DeviceIdentity.ephemeral(name: "book")
        let other = try DeviceIdentity.ephemeral(name: "air")
        let chain = [[UInt8](identity.certificateDER), [UInt8](other.certificateDER)]
        #expect(BelfryServer.connectionPin(ConnectionInfo(isSecure: true, peerCertificateChain: chain)) == identity.pin)
        #expect(BelfryServer.connectionPin(ConnectionInfo(isSecure: true)) == nil)
        #expect(BelfryServer.connectionPin(ConnectionInfo()) == nil)
        #expect(BelfryServer.connectionPin(ConnectionInfo(isSecure: true, peerCertificateChain: [[1, 2, 3]])) == nil)
    }

    @Test func twoPairedDevicesAreToldApart() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let bookClient = server.client(book)
            let airClient = server.client(air)
            #expect(try await bookClient.device().keyHash == book.pin.hex)
            #expect(try await bookClient.device().deviceName == "client")
            #expect(try await airClient.device().keyHash == air.pin.hex)
            #expect(try await airClient.device().deviceName == "client 2")

            let mine = try await bookClient.create(CreateTerminalRequest(command: "echo"))
            let theirs = try await airClient.create(CreateTerminalRequest(command: "echo"))
            #expect(mine.creator == .device(name: "client", keyHash: book.pin.hex))
            #expect(theirs.creator == .device(name: "client 2", keyHash: air.pin.hex))

            // Each controls only its own; with observeOthers each sees both.
            #expect(Set(try await bookClient.terminals().map(\.id)) == [mine.id, theirs.id])
            let notTheirs = BelfryClientError.http(status: 409,
                                                   message: "not permitted: only the device that created this terminal may do that",
                                                   code: BelfryErrorCode.notPermitted)
            await #expect(throws: notTheirs) { try await bookClient.terminate(theirs.id) }
            await #expect(throws: notTheirs) { try await airClient.terminate(mine.id) }
            try await airClient.terminate(theirs.id)
        }
    }

    @Test func unpairingDropsOnlyThatDevicesStreams() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let bookClient = server.client(book)
            let airClient = server.client(air)
            let created = try await bookClient.create(CreateTerminalRequest(command: "echo"))
            let bookStream = bookClient.stream(created.id, role: .controller)
            let bookFrames = FrameReader(bookStream)
            #expect(try await bookFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await bookFrames.next() == .replayEnd)
            _ = try await bookFrames.next()
            let airFrames = FrameReader(airClient.stream(created.id, role: .observer))
            #expect(try await airFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await airFrames.next() == .replayEnd)
            _ = try await airFrames.next()
            #expect(server.server.liveStreams.count == 2)

            #expect(try server.server.unpair(air.pin) == 1)
            await #expect(throws: (any Error).self) {
                while true { _ = try await airFrames.next() }
            }
            #expect(server.server.liveStreams.count == 1)
            try await bookStream.send(.input(Data("still here".utf8)))
            #expect(try await bookFrames.next() == .output(Data("still here".utf8)))
        }
    }

    @Test func restAndStreamsOverMutualTLS() async throws {
        let clientIdentity = try DeviceIdentity.ephemeral(name: "client")
        try await LoopbackServer.with(pairedClients: [clientIdentity]) { server in
        let client = server.client(clientIdentity)

        let info = try await client.info()
        #expect(info.keyHash == server.serverIdentity.pin.hex)

        let created = try await client.create(CreateTerminalRequest(command: "echo", columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600))
        #expect(created.state == .running)
        #expect(try await client.terminals().map(\.id) == [created.id])

        // Controller: the grid, no replay yet, the grid again, then live echo.
        let controller = client.stream(created.id, role: .controller)
        let controllerFrames = FrameReader(controller)
        #expect(try await controllerFrames.next() == .geometry(TerminalGrid(columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600)))
        #expect(try await controllerFrames.next() == .replayEnd)
        #expect(try await controllerFrames.next() == .geometry(TerminalGrid(columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600)))
        try await controller.send(.input(Data("hi".utf8)))
        #expect(try await controllerFrames.next() == .output(Data("hi".utf8)))

        // Observer: the earlier output arrives as replay, marked as such.
        let observer = client.stream(created.id, role: .observer)
        let observerFrames = FrameReader(observer)
        #expect(try await observerFrames.next() == .geometry(TerminalGrid(columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600)))
        #expect(try await observerFrames.next() == .replay(Data("hi".utf8)))
        #expect(try await observerFrames.next() == .replayEnd)
        #expect(try await observerFrames.next() == .geometry(TerminalGrid(columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600)))

        try await observer.send(.input(Data("nope".utf8)))
        guard case .error = try await observerFrames.next() else {
            Issue.record("observer input was not refused")
            return
        }

        try await controller.send(.resize(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)))
        #expect(try await controllerFrames.next() == .geometry(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)))
        #expect(try await observerFrames.next() == .geometry(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)))
        try await controller.send(.input(Data("!".utf8)))
        #expect(try await controllerFrames.next() == .output(Data("!".utf8)))
        #expect(try await observerFrames.next() == .output(Data("!".utf8)))

        try await controller.send(.input(Data("title vim".utf8)))
        #expect(try await controllerFrames.next() == .metadata(TerminalMetadata(title: "vim")))
        #expect(try await observerFrames.next() == .metadata(TerminalMetadata(title: "vim")))

        // A second controller demotes the first, whose input is then refused.
        let second = client.stream(created.id, role: .controller)
        let secondFrames = FrameReader(second)
        #expect(try await secondFrames.next() == .geometry(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)))
        #expect(try await secondFrames.next() == .replay(Data("hi!".utf8)))
        #expect(try await secondFrames.next() == .replayEnd)
        #expect(try await secondFrames.next() == .geometry(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)))
        #expect(try await controllerFrames.next() == .role(.observer))
        try await controller.send(.input(Data("late".utf8)))
        guard case .error = try await controllerFrames.next() else {
            Issue.record("demoted controller input was not refused")
            return
        }

        // Closing every stream detaches; the terminal keeps running.
        controller.close()
        observer.close()
        second.close()
        #expect(try await client.terminals().first?.state == .running)
        let again = client.stream(created.id, role: .observer)
        let againFrames = FrameReader(again)
        #expect(try await againFrames.next() == .geometry(TerminalGrid(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)))
        #expect(try await againFrames.next() == .replay(Data("hi!".utf8)))
        #expect(try await againFrames.next() == .replayEnd)
        _ = try await againFrames.next()

        // DELETE ends it: attached clients get exited.
        await #expect(throws: BelfryClientError.http(status: 409, message: "terminal \(created.id) is running", code: BelfryErrorCode.conflict)) {
            try await client.forget(created.id)
        }
        try await client.terminate(created.id)
        guard case .exited(code: 0, _) = try await againFrames.next() else {
            Issue.record("expected exited")
            return
        }
        #expect(try await client.terminals().first?.state == .exited(code: 0))
        again.close()
        try await client.forget(created.id)
        #expect(try await client.terminals().isEmpty)

        await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal missing", code: BelfryErrorCode.notFound)) {
            try await client.terminate("missing")
        }
        }
    }

    /// Off loopback the API is served through a BSD-socket relay (Network.framework listeners
    /// don't complete handshakes over Tailscale's utun). Everything must work through it, and
    /// shutdown must still finish with a connection open.
    @Test(.timeLimit(.minutes(1))) func wildcardAddressServesMutualTLSThroughTheRelay() async throws {
        let paired = try DeviceIdentity.ephemeral(name: "paired")
        let stranger = try DeviceIdentity.ephemeral(name: "stranger")
        let server = try await LoopbackServer.start(pairedClients: [paired], host: "0.0.0.0")
        do {
            #expect(server.address.hasPrefix("[::]:"))
            let client = server.client(paired)
            #expect(try await client.info().keyHash == server.serverIdentity.pin.hex)
            await #expect(throws: (any Error).self) { try await server.client(stranger).info() }

            let created = try await client.create(CreateTerminalRequest(command: "echo", columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480))
            let controller = client.stream(created.id, role: .controller)
            let frames = FrameReader(controller)
            #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)))
            #expect(try await frames.next() == .replayEnd)
            _ = try await frames.next()
            let payload = Data((0..<200_000).map { UInt8($0 % 251) })
            try await controller.send(.input(payload))
            var echoed = Data()
            while echoed.count < payload.count {
                guard case .output(let bytes) = try await frames.next() else { continue }
                echoed.append(bytes)
            }
            #expect(echoed == payload)
            try await server.shutdown()
        } catch {
            try? await server.shutdown()
            throw error
        }
    }

    /// Darwin lets `[::]:port` bind next to a socket on `127.0.0.1:port`, and loopback
    /// connections then reach that socket: a plain HTTP server there failed the client's
    /// handshake with -9836 (issue 0060). The relay refuses such a port instead.
    @Test(.timeLimit(.minutes(1))) func wildcardRelayRefusesAPortALoopbackListenerHolds() async throws {
        let paired = try DeviceIdentity.ephemeral(name: "paired")
        for host in ["127.0.0.1", "::1"] {
            let holder = try BSDSocketListener(configuration: .init(host: host, port: 0))
            let port = try await holder.start()
            #expect(!TCPRelay.loopbackIsFree(port))
            await #expect(throws: TransportError.failed(code: EADDRINUSE)) {
                try await LoopbackServer.start(pairedClients: [paired], host: "0.0.0.0", port: port).shutdown()
            }
            await holder.close()
        }
    }

    @Test func loopbackAddressIsServedDirectly() async throws {
        let paired = try DeviceIdentity.ephemeral(name: "paired")
        try await LoopbackServer.with(pairedClients: [paired]) { server in
            #expect(server.address == "127.0.0.1:\(server.port)")
        }
    }

    @Test func unpairedClientFailsTheHandshake() async throws {
        let paired = try DeviceIdentity.ephemeral(name: "paired")
        let stranger = try DeviceIdentity.ephemeral(name: "stranger")
        try await LoopbackServer.with(pairedClients: [paired]) { server in
            await #expect(throws: (any Error).self) { try await server.client(stranger).info() }
            await #expect(throws: (any Error).self) { try await server.client(nil).info() }
            let info = try await server.client(paired).info()
            #expect(info.name == "loopback")
        }
    }

    @Test func clientRejectsAServerWithTheWrongKey() async throws {
        let clientIdentity = try DeviceIdentity.ephemeral(name: "client")
        let impostorPin = try DeviceIdentity.ephemeral(name: "impostor").pin
        try await LoopbackServer.with(pairedClients: [clientIdentity]) { server in
            await #expect(throws: (any Error).self) {
                try await server.client(clientIdentity, pin: impostorPin).info()
            }
        }
    }
}
#endif
