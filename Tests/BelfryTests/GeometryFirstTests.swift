// GeometryFirstTests.swift

#if os(macOS)
import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Issue 0089: every stream attach sends the grid before the replay, so an observer draws the
/// replay at the controller's size, and again after `replayEnd`.
@Suite(.timeLimit(.minutes(1)))
struct GeometryFirstTests {
    let book = ClientIdentity(deviceName: "book", keyHash: "b00c")

    func bytes(_ text: String) -> Data { Data(text.utf8) }

    @Test func theCapabilityIsPinned() {
        #expect(ServerCapability.streamGeometryFirst == "stream.geometryFirst")
        #expect(DataCapability(ServerCapability.streamGeometryFirst) == nil)
        #expect(BelfryServer.features(of: EchoProvider()).contains(ServerCapability.streamGeometryFirst))
    }

    @Test func theGridOpensTheStream() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(columns: 100, rows: 30), for: book)
        await provider.print(bytes("hello"), to: created.id)
        let attachment = try await provider.attach(created.id, role: .observer, for: book)
        let grid = TerminalGrid(columns: 100, rows: 30)
        #expect(BelfryServer.openingFrames(for: attachment) == [.geometry(grid), .replay(bytes("hello")), .replayEnd, .geometry(grid)])

        let since = BelfryServer.openingFrames(for: attachment, replay: StreamReplayRequest(since: 0))
        #expect(since == [.replayPosition(ReplayPosition(start: 0, end: 5, truncated: false, droppedBytes: 0)), .geometry(grid),
                          .replay(bytes("hello")), .replayEnd, .geometry(grid)])
        await attachment.detach()
    }

    @Test func anObserverOpensAtTheControllersSize() async throws {
        let bookIdentity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [bookIdentity]) { server in
            let client = server.client(bookIdentity)
            #expect(try await client.info().offers(ServerCapability.streamGeometryFirst))
            let created = try await client.create(CreateTerminalRequest())
            await server.provider.print(bytes("hello"), to: created.id)

            let controller = client.stream(created.id, role: .controller)
            let controllerFrames = FrameReader(controller)
            let initial = TerminalGrid(columns: 80, rows: 24)
            #expect(try await controllerFrames.next() == .geometry(initial))
            #expect(try await controllerFrames.next() == .replay(bytes("hello")))
            #expect(try await controllerFrames.next() == .replayEnd)
            #expect(try await controllerFrames.next() == .geometry(initial))
            let resized = TerminalGrid(columns: 100, rows: 30)
            try await controller.send(.resize(resized))
            #expect(try await controllerFrames.next() == .geometry(resized))

            let observer = FrameReader(client.stream(created.id, role: .observer))
            #expect(try await observer.next() == .geometry(resized))
            #expect(try await observer.next() == .replay(bytes("hello")))
            #expect(try await observer.next() == .replayEnd)
            #expect(try await observer.next() == .geometry(resized))
        }
    }
}
#endif
