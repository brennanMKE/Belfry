// PermissionsTests.swift

#if os(macOS)
@testable import BelfryClient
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
        #expect(resolved.info == DeviceInfo(deviceName: "me", keyHash: me.hex, permissions: ["controlOwn", "observeOthers", "logs"]))
    }

    @Test func permissionNamesRoundTripAndIgnoreUnknownOnes() {
        let all: DevicePermissions = [.controlOwn, .observeOthers, .observeLocal, .mcp, .logs]
        #expect(all.names == ["controlOwn", "observeOthers", "observeLocal", "mcp", "logs"])
        #expect(DevicePermissions.standard == [.controlOwn, .observeOthers, .logs])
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
            #expect(device.permissions == ["controlOwn", "observeOthers", "logs"])
            #expect(device.usage?.active == 1)

            // Another standard device sees and observes it, but may not control, end or forget it.
            #expect(try await airClient.terminals().map(\.id) == [created.id])
            let notTheirs = "not permitted: only the device that created this terminal may do that"
            await #expect(throws: BelfryClientError.http(status: 409, message: notTheirs, code: BelfryErrorCode.notPermitted)) {
                try await airClient.terminate(created.id)
            }
            await #expect(throws: BelfryClientError.http(status: 409, message: notTheirs, code: BelfryErrorCode.notPermitted)) {
                try await airClient.forget(created.id)
            }
            try await expectRefused(airClient.stream(created.id, role: .controller), notTheirs)
            let observer = FrameReader(airClient.stream(created.id, role: .observer))
            #expect(try await observer.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()

            // The local terminal is hidden until the server's user opts this device in.
            await #expect(throws: BelfryClientError.http(status: 404, message: "no terminal \(local.id)", code: BelfryErrorCode.notFound)) {
                try await airClient.terminate(local.id)
            }
            try await expectRefused(airClient.stream(local.id, role: .observer), "no terminal \(local.id)")
            try server.server.setPermissions(.standard.union(.observeLocal), for: air.pin)
            #expect(try await airClient.terminals().map(\.id).sorted() == [created.id, local.id].sorted())
            let localObserver = FrameReader(airClient.stream(local.id, role: .observer))
            #expect(try await localObserver.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await localObserver.next() == .replayEnd)
            try await expectRefused(airClient.stream(local.id, role: .controller),
                                    "not permitted: terminals opened on this Mac can only be observed")

            // An observe-only device can't create.
            try server.server.setPermissions([.observeOthers], for: air.pin)
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: this device may not create terminals", code: BelfryErrorCode.notPermitted)) {
                _ = try await airClient.create(CreateTerminalRequest())
            }

            // The owner still controls and ends its own.
            let controller = FrameReader(bookClient.stream(created.id, role: .controller))
            #expect(try await controller.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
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
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: this device is not paired", code: BelfryErrorCode.notPermitted)) {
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
            #expect(try await mine.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await mine.next() == .replayEnd)
            _ = try await mine.next()

            let airClient = server.client(air)
            let watching = FrameReader(airClient.stream(created.id, role: .observer))
            #expect(try await watching.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await watching.next() == .replayEnd)
            _ = try await watching.next()
            #expect(server.server.liveStreams.count == 2)

            // Adding a permission keeps streams; taking one away drops only that device's.
            try server.server.setPermissions(.standard.union(.mcp), for: air.pin)
            #expect(server.server.liveStreams.count == 2)
            try server.server.setPermissions([.controlOwn], for: air.pin)
            // 0072: 4001, so the client knows to open it again; the reopen is checked against
            // the new permissions and refused by policy.
            await #expect(throws: BelfryStreamEnd.permissionsChanged(reason: BelfryCloseReason.permissionsChanged)) {
                while true { _ = try await watching.next() }
            }
            #expect(server.server.liveStreams.count == 1)
            let reopened = FrameReader(airClient.stream(created.id, role: .observer))
            #expect(try await reopened.next() == .error("no terminal \(created.id)"))
            await #expect(throws: BelfryStreamEnd.policy(reason: "no terminal \(created.id)")) { _ = try await reopened.next() }
        }
    }

    @Test func unpairingClosesTheDevicesStreamsByPolicy() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest())
            let stream = FrameReader(client.stream(created.id, role: .controller))
            #expect(try await stream.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await stream.next() == .replayEnd)
            _ = try await stream.next()
            #expect(try server.server.unpair(book.pin) == 1)
            await #expect(throws: BelfryStreamEnd.policy(reason: BelfryCloseReason.deviceUnpaired)) {
                while true { _ = try await stream.next() }
            }
        }
    }

    @Test func streamEndsDecodeCloseCodes() {
        let changed = BelfryStreamEnd(closeCode: 1005, closeReason: Data([0x0F, 0xA1]) + Data("device permissions changed".utf8))
        #expect(changed == .permissionsChanged(reason: "device permissions changed"))
        #expect(changed?.shouldReconnect == true)
        #expect(BelfryStreamEnd(closeCode: 4001, closeReason: nil) == .permissionsChanged(reason: ""))
        #expect(BelfryStreamEnd(closeCode: 1008, closeReason: Data("signed out".utf8)) == .policy(reason: "signed out"))
        #expect(BelfryStreamEnd.policy(reason: "").shouldReconnect == false)
        let restarting = BelfryStreamEnd(closeCode: 1005, closeReason: Data([0x03, 0xF5]) + Data("server restarting".utf8))
        #expect(restarting == .tryAgainLater(reason: "server restarting"))
        #expect(restarting?.shouldReconnect == true)
        #expect(BelfryStreamEnd(closeCode: 1011, closeReason: nil) == .closed(code: 1011, reason: ""))
        #expect(BelfryStreamEnd(closeCode: 1000, closeReason: nil) == nil)
        #expect(BelfryStreamEnd(closeCode: 0, closeReason: nil) == nil)
        #expect(BelfryStreamEnd(closeCode: 1005, closeReason: nil) == nil)
        #expect(BelfryStreamEnd(closeCode: 1006, closeReason: nil) == nil)
    }
}

/// 0053: the `logs` bit, on by default wherever controlOwn is, granted once to devices paired
/// before it existed.
@Suite struct DefaultPermissionsTests {
    let control = KeyPin(hex: String(repeating: "a", count: 64))
    let watcher = KeyPin(hex: String(repeating: "b", count: 64))

    /// `paired-devices.json` as servers before 0053 wrote it: no `defaultsApplied`.
    var oldJSON: String {
        """
        [
          {"name": "book", "pairedAt": "2026-12-01T10:00:00Z", "permissions": 3, "pin": {"hex": "\(control.hex)"}},
          {"lastConnectedAt": "2026-12-02T10:00:00Z", "name": "air", "pairedAt": "2026-12-01T11:00:00Z", "permissions": 2,
           "pin": {"hex": "\(watcher.hex)"}}
        ]
        """
    }

    func oldStore() throws -> (URL, FilePairedDeviceStore) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-defaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "paired-devices.json")
        try Data(oldJSON.utf8).write(to: url)
        return (url, try FilePairedDeviceStore(url: url))
    }

    @Test func oldJSONDecodesWithNoDefaultsAppliedAndKeepsUnknownBits() throws {
        let (url, store) = try oldStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(store.device(for: control)?.permissions == [.controlOwn, .observeOthers])
        #expect(store.device(for: control)?.defaultsApplied == [])
        #expect(store.device(for: watcher)?.lastConnectedAt != nil)

        let future = try JSONDecoder().decode(DevicePermissions.self, from: Data("\((1 << 9) | 1)".utf8))
        #expect(future.rawValue == (1 << 9) | 1)
        #expect(future.names == ["controlOwn"])
        #expect(DevicePermissions(names: ["controlOwn", "exec"]) == .controlOwn)
    }

    @Test func aStoreFromBeforeLogsIsMigratedOnceToControlOwnDevicesOnly() throws {
        let (url, store) = try oldStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let granted = try store.applyDefaultPermissions()
        #expect(granted.map(\.pin) == [control])
        #expect(store.device(for: control)?.permissions == [.controlOwn, .observeOthers, .logs])
        #expect(store.device(for: watcher)?.permissions == [.observeOthers])

        let reloaded = try FilePairedDeviceStore(url: url)
        #expect(reloaded.device(for: control)?.permissions == [.controlOwn, .observeOthers, .logs])
        #expect(reloaded.device(for: control)?.defaultsApplied == .defaultOn)
        #expect(reloaded.device(for: watcher)?.defaultsApplied == .defaultOn)
        #expect(reloaded.device(for: watcher)?.lastConnectedAt == store.device(for: watcher)?.lastConnectedAt)

        let written = try Data(contentsOf: url)
        #expect(try reloaded.applyDefaultPermissions().isEmpty)
        #expect(try Data(contentsOf: url) == written)
    }

    @Test func anOwnerWhoTurnsLogsOffKeepsItOff() throws {
        let (url, store) = try oldStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.applyDefaultPermissions()
        let server = BelfryServer(configuration: .init(info: ServerInfo(name: "s", serverVersion: "test", keyHash: watcher.hex)),
                                  provider: EchoProvider(), devices: store)
        try server.setPermissions([.controlOwn, .observeOthers], for: control)
        try server.setPermissions([.controlOwn, .observeOthers], for: watcher)

        let restarted = try FilePairedDeviceStore(url: url)
        #expect(try restarted.applyDefaultPermissions().isEmpty)
        #expect(restarted.device(for: control)?.permissions == [.controlOwn, .observeOthers])
        #expect(restarted.device(for: watcher)?.permissions == [.controlOwn, .observeOthers])
    }

    @Test func newDevicesHaveLogsAndNeedNoMigration() throws {
        let device = PairedDevice(pin: control, name: "book", pairedAt: Date())
        #expect(device.permissions == [.controlOwn, .observeOthers, .logs])
        #expect(device.defaultsApplied == .defaultOn)
        let store = InMemoryPairedDeviceStore([device, PairedDevice(pin: watcher, name: "air", pairedAt: Date(), permissions: .controlOwn)])
        #expect(try store.applyDefaultPermissions().isEmpty)
        #expect(store.device(for: watcher)?.permissions == .controlOwn)

        let encoded = try JSONEncoder().encode(device)
        #expect(try JSONDecoder().decode(PairedDevice.self, from: encoded) == device)
        #expect(String(decoding: encoded, as: UTF8.self).contains("\"defaultsApplied\":16"))
    }

    @Test func logsIsCheckedLikeAnyOtherPermission() {
        let device = PairedDevice(pin: control, name: "book", pairedAt: Date(), permissions: .controlOwn)
        let service = LogsServiceStub()
        #expect(!service.isOffered(to: Caller(device: device)))
        var withLogs = device
        withLogs.permissions.insert(.logs)
        #expect(service.isOffered(to: Caller(device: withLogs)))
        #expect(service.isPermitted(Caller(device: withLogs), topic: "stream"))
        var observer = withLogs
        observer.permissions = [.observeOthers, .logs]
        #expect(!service.isOffered(to: Caller(device: observer)))
    }
}

/// A service that needs `logs`, using `DataService`'s default checks.
private struct LogsServiceStub: DataService {
    let name = "logs"
    let version = 1
    var permissions: DevicePermissions { [.controlOwn, .logs] }
    func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        throw DataError(code: .unknownRequest)
    }
}
#endif
