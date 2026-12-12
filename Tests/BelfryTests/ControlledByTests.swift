// ControlledByTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
import Foundation
import Testing

/// Issue 0082: `TerminalInfo.controlledBy` names the controller comparably, and `ifUncontrolled`
/// lets a client take back its own control.
@Suite(.timeLimit(.minutes(1)))
struct ControlledByTests {
    let book = ClientIdentity(deviceName: "book", keyHash: "b00c")
    let air = ClientIdentity(deviceName: "air", keyHash: "a1a1")

    @Test func theWireShapeIsPinnedAndOptional() throws {
        var info = TerminalInfo(id: "t", title: "t", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24)
        let bare = String(decoding: try BelfryJSON.encoder().encode(info), as: UTF8.self)
        #expect(!bare.contains("controlledBy"))

        info.controller = "book"
        info.controlledBy = .device(name: "book", keyHash: "b00c")
        let data = try BelfryJSON.encoder().encode(info)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let controlledBy = try #require(object["controlledBy"] as? [String: String])
        #expect(controlledBy == ["type": "device", "deviceName": "book", "keyHash": "b00c"])
        #expect(try BelfryJSON.decoder().decode(TerminalInfo.self, from: data) == info)

        info.controlledBy = .local(client: "batty")
        let local = try #require(try JSONSerialization.jsonObject(with: try BelfryJSON.encoder().encode(info)) as? [String: Any])
        #expect(local["controlledBy"] as? [String: String] == ["type": "local", "client": "batty"])

        var older = object
        older["controlledBy"] = nil
        let decoded = try BelfryJSON.decoder().decode(TerminalInfo.self, from: try JSONSerialization.data(withJSONObject: older))
        #expect(decoded.controller == "book" && decoded.controlledBy == nil)
    }

    @Test func theHelpersCompareIdentities() {
        var info = TerminalInfo(id: "t", title: "t", createdAt: Date(), columns: 80, rows: 24)
        #expect(!info.isControlled(byDevice: "b00c") && !info.isControlled(byLocalClient: "batty"))
        info.controlledBy = .device(name: "book", keyHash: "b00c")
        #expect(info.isControlled(byDevice: "b00c") && !info.isControlled(byDevice: "a1a1"))
        #expect(book.isController(of: info) && !air.isController(of: info) && !ClientIdentity.local("batty").isController(of: info))
        info.controlledBy = .local(client: "batty")
        #expect(info.isControlled(byLocalClient: "batty") && !info.isControlled(byLocalClient: "kolo"))
        #expect(ClientIdentity.local("batty").isController(of: info) && !ClientIdentity.local("kolo").isController(of: info))
        #expect(!book.isController(of: info))
        // The server's own user has nothing to compare, so it is never recognised.
        info.controlledBy = nil
        info.controller = "me"
        #expect(!ClientIdentity(deviceName: "me").isController(of: info))
    }

    @Test func itIsSetAndClearedWithTheController() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: book)
        let observer = try await provider.attach(created.id, role: .observer, for: air)
        #expect(try #require(await provider.info(created.id)).controlledBy == nil)

        let controller = try await provider.attach(created.id, role: .controller, for: book)
        var info = try #require(await provider.info(created.id))
        #expect(info.controller == "book" && info.controlledBy == .device(name: "book", keyHash: "b00c"))
        await controller.detach()
        info = try #require(await provider.info(created.id))
        #expect(info.controller == nil && info.controlledBy == nil)

        let local = try await provider.attach(created.id, role: .controller, for: .local("batty"))
        #expect(try #require(await provider.info(created.id)).controlledBy == .local(client: "batty"))
        _ = local
        try await provider.terminate(created.id, by: book)
        info = try #require(await provider.info(created.id))
        #expect(info.controller == nil && info.controlledBy == nil)
        _ = observer
    }

    @Test func theSameDeviceTakesItsOwnControlAndDemotesTheOldStream() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: book)
        let stale = try await provider.attach(created.id, role: .controller, for: book)
        let fresh = try await provider.attachIfUncontrolled(created.id, for: book)
        #expect(await fresh.role == .controller)
        #expect(await stale.role == .observer)
        var staleFrames = stale.frames.makeAsyncIterator()
        #expect(await staleFrames.next() == .role(.observer))
        let info = try #require(await provider.info(created.id))
        #expect(info.controlledBy == .device(name: "book", keyHash: "b00c") && info.observerCount == 1)
        // Input from the new controller reaches the terminal; the old one is an observer.
        var freshFrames = fresh.frames.makeAsyncIterator()
        await fresh.receive(.input(Data("x".utf8)))
        #expect(await freshFrames.next() == .output(Data("x".utf8)))
    }

    @Test func anotherDeviceIsStillRefusedAndNothingChanges() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: book)
        let controller = try await provider.attach(created.id, role: .controller, for: book)
        await #expect(throws: PTYProviderError.controlled("terminal \(created.id) is controlled by another client")) {
            _ = try await provider.attachIfUncontrolled(created.id, for: air)
        }
        await #expect(throws: PTYProviderError.controlled("terminal \(created.id) is controlled by another client")) {
            _ = try await provider.attachIfUncontrolled(created.id, for: .local("book"))
        }
        #expect(await controller.role == .controller)
        let info = try #require(await provider.info(created.id))
        #expect(info.controlledBy == .device(name: "book", keyHash: "b00c") && info.observerCount == 0)
        var frames = controller.frames.makeAsyncIterator()
        await controller.receive(.input(Data("y".utf8)))
        #expect(await frames.next() == .output(Data("y".utf8)))
    }

    @Test func theShellProviderRecognisesItsOwnControl() async throws {
        let shell = ShellProviderTests()
        let provider = shell.makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: book)
        let stale = try await provider.attach(info.id, role: .controller, for: book)
        #expect(await provider.terminals().first { $0.id == info.id }?.controlledBy == .device(name: "book", keyHash: "b00c"))
        await #expect(throws: PTYProviderError.controlled("terminal \(info.id) is controlled by another client")) {
            _ = try await provider.attachIfUncontrolled(info.id, for: air)
        }
        #expect(await stale.role == .controller)

        let fresh = try await provider.attachIfUncontrolled(info.id, for: book)
        #expect(await fresh.role == .controller)
        _ = try await shell.read(stale) { frame, _ in frame == .role(.observer) }
        #expect(await stale.role == .observer)
        let current = try #require(await provider.terminals().first { $0.id == info.id })
        #expect(current.controlledBy == .device(name: "book", keyHash: "b00c") && current.observerCount == 1)

        try await provider.terminate(info.id, by: book)
        _ = try await shell.read(fresh) { frame, _ in if case .exited = frame { true } else { false } }
        let ended = try #require(await provider.terminals().first { $0.id == info.id })
        #expect(ended.controller == nil && ended.controlledBy == nil)
    }

    @Test func theLocalTierRecognisesTheSameClient() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider)
        let created = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        let stale = try await tier.attach(created.id, role: .controller, for: .local("batty"), secret: nil)
        await #expect(throws: PTYProviderError.controlled("terminal \(created.id) is controlled by another client")) {
            _ = try await tier.attach(created.id, role: .controller, ifUncontrolled: true, for: .local("kolo"), secret: nil)
        }
        #expect(await stale.role == .controller)
        let fresh = try await tier.attach(created.id, role: .controller, ifUncontrolled: true, for: .local("batty"), secret: nil)
        #expect(await fresh.role == .controller)
        #expect(await stale.role == .observer)
        #expect(try await tier.terminal(created.id).controlledBy == .local(client: "batty"))

        // The local socket's terminal list carries it too.
        let server = try await LocalSocketServer.start(provider: provider)
        let response = try await rawRequest(server.path, .get, BelfryPaths.terminals)
        #expect(response.code == 200)
        let listed = try BelfryJSON.decoder().decode([TerminalInfo].self, from: response.body)
        #expect(listed.first { $0.id == created.id }?.isControlled(byLocalClient: "batty") == true)
        try await server.stop()
    }

    /// One device's two clients stand in for a stale and a relaunched one; a local client is the
    /// other identity, since a device controls only what it created.
    @Test func overTheWire() async throws {
        let bookIdentity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [bookIdentity]) { server in
            let staleClient = server.client(bookIdentity)
            let relaunched = server.client(bookIdentity)
            let created = try await staleClient.create(CreateTerminalRequest())
            let ownHash = try await relaunched.device().keyHash
            #expect(ownHash == bookIdentity.pin.hex)

            let stale = staleClient.stream(created.id, role: .controller, ifUncontrolled: true)
            let staleFrames = FrameReader(stale)
            #expect(try await staleFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await staleFrames.next() == .replayEnd)
            _ = try await staleFrames.next()
            var listed = try #require(try await relaunched.terminals().first)
            #expect(listed.controlledBy == .device(name: "client", keyHash: ownHash))
            #expect(listed.isControlled(byDevice: ownHash))

            // The same device: taken, and the stale stream is demoted.
            let fresh = relaunched.stream(created.id, role: .controller, ifUncontrolled: true)
            let freshFrames = FrameReader(fresh)
            #expect(try await freshFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await freshFrames.next() == .replayEnd)
            #expect(try await staleFrames.next() == .role(.observer))
            _ = try await freshFrames.next()
            try await fresh.send(.input(Data("mine again".utf8)))
            #expect(try await freshFrames.next() == .output(Data("mine again".utf8)))
            listed = try #require(try await relaunched.terminals().first)
            #expect(listed.isControlled(byDevice: ownHash) && listed.observerCount == 1)

            // Another identity (a local client) takes control; the device is now refused with 4002.
            let local = try await server.provider.attach(created.id, role: .controller, for: .local("batty"))
            #expect(try await freshFrames.next() == .role(.observer))
            listed = try #require(try await relaunched.terminals().first)
            #expect(!listed.isControlled(byDevice: ownHash) && listed.controlledBy == .local(client: "batty"))
            let refused = FrameReader(relaunched.stream(created.id, role: .controller, ifUncontrolled: true))
            #expect(try await refused.next() == .error("terminal \(created.id) is controlled by another client"))
            await #expect(throws: BelfryStreamEnd.controlled(reason: BelfryCloseReason.controlled)) { _ = try await refused.next() }
            #expect(await local.role == .controller)
            #expect(try await relaunched.terminals().first?.controlledBy == .local(client: "batty"))
            stale.close()
            fresh.close()
            withExtendedLifetime((staleClient, relaunched, local)) {}
        }
    }
}
#endif
