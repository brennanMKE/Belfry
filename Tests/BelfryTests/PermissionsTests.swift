// PermissionsTests.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

@Suite struct CallerTests {
    let me = try! DeviceIdentity.ephemeral(name: "me").pin
    let other = try! DeviceIdentity.ephemeral(name: "other").pin

    func caller(_ permissions: DevicePermissions) -> Caller {
        Caller(device: PairedDevice(pin: me, name: "me", pairedAt: Date(), permissions: permissions))
    }

    func terminal(owner: KeyPin?) -> TerminalInfo {
        TerminalInfo(id: "t", title: "t", createdAt: Date(), columns: 80, rows: 24,
                     creator: owner.map { .device(name: "x", keyHash: $0.hex) })
    }

    func outcome(_ caller: Caller, _ action: Caller.Action, _ terminal: TerminalInfo) -> String {
        do {
            try caller.check(action, on: terminal)
            return "ok"
        } catch .notFound {
            return "hidden"
        } catch .notPermitted {
            return "refused"
        } catch {
            return "\(error)"
        }
    }

    @Test func standardControlsItsOwnAndObservesOthers() {
        let standard = caller(.standard)
        let mine = terminal(owner: me), theirs = terminal(owner: other), local = terminal(owner: nil)
        #expect(Caller.Action.allForTests.map { outcome(standard, $0, mine) } == ["ok", "ok", "ok", "ok"])
        #expect(Caller.Action.allForTests.map { outcome(standard, $0, theirs) } == ["ok", "refused", "refused", "refused"])
        #expect(Caller.Action.allForTests.map { outcome(standard, $0, local) } == ["hidden", "hidden", "hidden", "hidden"])
        #expect(standard.canSee(mine) && standard.canSee(theirs) && !standard.canSee(local))
        #expect(throws: Never.self) { try standard.checkCreate() }
    }

    @Test func observingLocalTerminalsIsOptInAndObserveOnly() {
        let local = terminal(owner: nil)
        let optedIn = caller([.controlOwn, .observeLocal])
        #expect(Caller.Action.allForTests.map { outcome(optedIn, $0, local) } == ["ok", "refused", "refused", "refused"])
        #expect(!optedIn.canSee(terminal(owner: other)))
        #expect(outcome(optedIn, .observe, terminal(owner: other)) == "hidden")
    }

    @Test func withoutControlOwnADeviceOnlyObserves() {
        let observer = caller([.observeOthers])
        #expect(throws: PTYProviderError.notPermitted("this device may not create terminals")) { try observer.checkCreate() }
        let mine = terminal(owner: me)
        #expect(Caller.Action.allForTests.map { outcome(observer, $0, mine) } == ["ok", "refused", "refused", "refused"])
        #expect(Caller.Action.allForTests.map { outcome(caller([]), $0, terminal(owner: other)) }
                    == ["hidden", "hidden", "hidden", "hidden"])
    }

    @Test func refusesUnidentifiedAndUnpairedCallers() throws {
        let devices = InMemoryPairedDeviceStore([PairedDevice(pin: me, name: "me", pairedAt: Date())])
        #expect(throws: PTYProviderError.notPermitted("the server can't identify this device")) {
            try Caller.resolve(nil, in: devices)
        }
        #expect(throws: PTYProviderError.notPermitted("this device is not paired")) {
            try Caller.resolve(other, in: devices)
        }
        let resolved = try Caller.resolve(me, in: devices)
        #expect(resolved.identity == ClientIdentity(deviceName: "me", keyHash: me.hex))
        #expect(resolved.info == DeviceInfo(deviceName: "me", keyHash: me.hex, permissions: ["controlOwn", "observeOthers"]))
    }

    @Test func permissionNamesRoundTripAndIgnoreUnknownOnes() {
        let all: DevicePermissions = [.controlOwn, .observeOthers, .observeLocal, .mcp]
        #expect(all.names == ["controlOwn", "observeOthers", "observeLocal", "mcp"])
        #expect(DevicePermissions(names: all.names) == all)
        #expect(DevicePermissions(names: ["observeLocal", "fly"]) == .observeLocal)
        #expect(DevicePermissions().names.isEmpty)
    }

    @Test func changedPermissionsPersist() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-permissions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "paired-devices.json")
        let store = try FilePairedDeviceStore(url: url)
        try store.save(PairedDevice(pin: me, name: "me", pairedAt: Date()))
        let server = BelfryServer(configuration: .init(info: ServerInfo(name: "s", serverVersion: "test", keyHash: other.hex)),
                                  provider: EchoProvider(), devices: store)
        #expect(try server.setPermissions([.observeOthers, .observeLocal], for: me)?.permissions == [.observeOthers, .observeLocal])
        #expect(try server.setPermissions(.standard, for: other) == nil)
        #expect(try FilePairedDeviceStore(url: url).device(for: me)?.permissions == [.observeOthers, .observeLocal])
    }

    @Test func aStoreThatCantSaveFailsSetPermissionsAndUnpair() throws {
        let store = UnwritablePairedDeviceStore([PairedDevice(pin: me, name: "me", pairedAt: Date())])
        let server = BelfryServer(configuration: .init(info: ServerInfo(name: "s", serverVersion: "test", keyHash: other.hex)),
                                  provider: EchoProvider(), devices: store)
        #expect(throws: UnwritablePairedDeviceStore.WriteFailed.self) { try server.setPermissions([.observeOthers], for: me) }
        #expect(throws: UnwritablePairedDeviceStore.WriteFailed.self) { try server.unpair(me) }
        #expect(store.device(for: me)?.permissions == .standard)
    }
}

extension Caller.Action {
    static let allForTests: [Caller.Action] = [.observe, .control, .terminate, .forget]
}

@Suite(.timeLimit(.minutes(1))) struct PermissionsEndToEndTests {
    func expectRefused(_ stream: BelfryStream, _ message: String) async throws {
        let frames = FrameReader(stream)
        #expect(try await frames.next() == .error(message))
        await #expect(throws: (any Error).self) { _ = try await frames.next() }
    }

    @Test func eachRouteAndTheStreamFollowTheCallersPermissions() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let bookClient = server.client(book)
            let airClient = server.client(air)

            let created = try await bookClient.create(CreateTerminalRequest(command: "echo"))
            #expect(created.creator == .device(name: "client", keyHash: book.pin.hex))
            let local = try await server.provider.create(CreateTerminalRequest(command: "local"),
                                                         for: ClientIdentity(deviceName: "server user"))
            #expect(try await bookClient.terminals().map(\.id) == [created.id])
            let device = try await bookClient.device()
            #expect(device.deviceName == "client" && device.keyHash == book.pin.hex)
            #expect(device.permissions == ["controlOwn", "observeOthers"])
            #expect(device.usage?.active == 1)

            // Another standard device sees and observes it, but may not control, end or forget it.
            #expect(try await airClient.terminals().map(\.id) == [created.id])
            let notTheirs = "not permitted: only the device that created this terminal may do that"
            await #expect(throws: BelfryClientError.http(status: 409, message: notTheirs)) {
                try await airClient.terminate(created.id)
            }
            await #expect(throws: BelfryClientError.http(status: 409, message: notTheirs)) {
                try await airClient.forget(created.id)
            }
            try await expectRefused(airClient.stream(created.id, role: .controller), notTheirs)
            let observer = FrameReader(airClient.stream(created.id, role: .observer))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()

            // The local terminal is hidden until the server's user opts this device in.
            await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal \(local.id)")) {
                try await airClient.terminate(local.id)
            }
            try await expectRefused(airClient.stream(local.id, role: .observer), "no terminal \(local.id)")
            try server.server.setPermissions([.controlOwn, .observeOthers, .observeLocal], for: air.pin)
            #expect(try await airClient.terminals().map(\.id).sorted() == [created.id, local.id].sorted())
            let localObserver = FrameReader(airClient.stream(local.id, role: .observer))
            #expect(try await localObserver.next() == .replayEnd)
            try await expectRefused(airClient.stream(local.id, role: .controller),
                                    "not permitted: terminals opened on this Mac can only be observed")

            // An observe-only device can't create.
            try server.server.setPermissions([.observeOthers], for: air.pin)
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: this device may not create terminals")) {
                _ = try await airClient.create(CreateTerminalRequest())
            }

            // The owner still controls and ends its own.
            let controller = FrameReader(bookClient.stream(created.id, role: .controller))
            #expect(try await controller.next() == .replayEnd)
            _ = try await controller.next()
            try await bookClient.terminate(created.id)
            try await bookClient.forget(created.id)
            #expect(try await bookClient.terminals().isEmpty)
        }
    }

    @Test func unknownAndUnpairedCallersAreRefused() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let stranger = try DeviceIdentity.ephemeral(name: "stranger")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest())

            // An unknown key, or none, fails the handshake: nothing is served, not even info.
            await #expect(throws: (any Error).self) { _ = try await server.client(stranger).info() }
            await #expect(throws: (any Error).self) { _ = try await server.client(nil).info() }

            // A device unpaired while its connection stays open is refused on that connection.
            server.devices.remove(book.pin)
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: this device is not paired")) {
                try await client.terminate(created.id)
            }
        }
    }

    @Test func takingAwayAPermissionDropsTheDevicesStreams() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let bookClient = server.client(book)
            let created = try await bookClient.create(CreateTerminalRequest())
            let mine = FrameReader(bookClient.stream(created.id, role: .controller))
            #expect(try await mine.next() == .replayEnd)
            _ = try await mine.next()

            let airClient = server.client(air)
            let watching = FrameReader(airClient.stream(created.id, role: .observer))
            #expect(try await watching.next() == .replayEnd)
            _ = try await watching.next()
            #expect(server.server.liveStreams.count == 2)

            // Adding a permission keeps streams; taking one away drops only that device's.
            try server.server.setPermissions([.controlOwn, .observeOthers, .mcp], for: air.pin)
            #expect(server.server.liveStreams.count == 2)
            try server.server.setPermissions([.controlOwn], for: air.pin)
            await #expect(throws: (any Error).self) {
                while true { _ = try await watching.next() }
            }
            #expect(server.server.liveStreams.count == 1)
            try await expectRefused(airClient.stream(created.id, role: .observer), "no terminal \(created.id)")
        }
    }
}
