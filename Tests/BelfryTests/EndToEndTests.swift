// EndToEndTests.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import NetworkTransport
import Testing

/// A BelfryServer on loopback with mutual TLS and real self-signed identities.
struct LoopbackServer {
    let port: UInt16
    let serverIdentity: DeviceIdentity
    let provider: EchoProvider
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>

    static func start(pairedClients: [DeviceIdentity], serverIdentity: DeviceIdentity? = nil) async throws -> LoopbackServer {
        let serverIdentity = try serverIdentity ?? DeviceIdentity.ephemeral(name: "server")
        let devices = InMemoryPairedDeviceStore(pairedClients.map {
            PairedDevice(pin: $0.pin, name: "client", pairedAt: Date())
        })
        let provider = EchoProvider()
        let server = BelfryServer(
            configuration: .init(host: "127.0.0.1", port: 0,
                                 identity: try TLSIdentity(secIdentity: serverIdentity.secIdentity),
                                 info: ServerInfo(name: "loopback", serverVersion: "test", keyHash: serverIdentity.pin.hex)),
            provider: provider, devices: devices)
        let (listening, listeningContinuation) = AsyncStream<[String]>.makeStream()
        let (stopSignal, stop) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await server.run(onListening: { listeningContinuation.yield($0) }) {
                for await _ in stopSignal { return }
            }
        }
        var iterator = listening.makeAsyncIterator()
        guard let address = await iterator.next()?.first,
              let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
            task.cancel()
            throw LoopbackError.notListening
        }
        return LoopbackServer(port: port, serverIdentity: serverIdentity, provider: provider, stop: stop, task: task)
    }

    /// Runs `body` against a fresh server and always shuts it down.
    static func with(pairedClients: [DeviceIdentity], serverIdentity: DeviceIdentity? = nil,
                     _ body: (LoopbackServer) async throws -> Void) async throws {
        let server = try await start(pairedClients: pairedClients, serverIdentity: serverIdentity)
        do {
            try await body(server)
            try await server.shutdown()
        } catch {
            try? await server.shutdown()
            throw error
        }
    }

    var url: URL { URL(string: "https://127.0.0.1:\(port)")! }

    func client(_ identity: DeviceIdentity?, pin: KeyPin? = nil) -> BelfryClient {
        BelfryClient(baseURL: url, serverPin: pin ?? serverIdentity.pin, identity: identity?.secIdentity)
    }

    func shutdown() async throws {
        stop.yield()
        stop.finish()
        try await task.value
    }
}

enum LoopbackError: Error {
    case notListening
    case streamEnded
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

    @Test func restAndStreamsOverMutualTLS() async throws {
        let clientIdentity = try DeviceIdentity.ephemeral(name: "client")
        try await LoopbackServer.with(pairedClients: [clientIdentity]) { server in
        let client = server.client(clientIdentity)

        let info = try await client.info()
        #expect(info.keyHash == server.serverIdentity.pin.hex)

        let created = try await client.create(CreateTerminalRequest(command: "echo", columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600))
        #expect(created.state == .running)
        #expect(try await client.terminals().map(\.id) == [created.id])

        // Controller: no replay yet, then the grid, then live echo.
        let controller = client.stream(created.id, role: .controller)
        let controllerFrames = FrameReader(controller)
        #expect(try await controllerFrames.next() == .replayEnd)
        #expect(try await controllerFrames.next() == .geometry(TerminalGrid(columns: 100, rows: 30, pixelWidth: 1000, pixelHeight: 600)))
        try await controller.send(.input(Data("hi".utf8)))
        #expect(try await controllerFrames.next() == .output(Data("hi".utf8)))

        // Observer: the earlier output arrives as replay, marked as such.
        let observer = client.stream(created.id, role: .observer)
        let observerFrames = FrameReader(observer)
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
        #expect(try await againFrames.next() == .replay(Data("hi!".utf8)))
        #expect(try await againFrames.next() == .replayEnd)
        _ = try await againFrames.next()

        // DELETE ends it: attached clients get exited.
        await #expect(throws: BelfryClientError.http(status: 409, message: "terminal \(created.id) is running")) {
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

        await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal missing")) {
            try await client.terminate("missing")
        }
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
