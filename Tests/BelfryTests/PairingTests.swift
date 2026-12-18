// PairingTests.swift

#if os(macOS)
import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

final class ManualClock: Sendable {
    private let current = Mutex(Date(timeIntervalSinceReferenceDate: 800_000_000))
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 += seconds } }
}

func nextEvent(_ iterator: inout AsyncStream<PairingCoordinator.Event>.AsyncIterator,
               where matches: (PairingCoordinator.Event) -> Bool) async -> PairingCoordinator.Event? {
    while let event = await iterator.next() {
        if matches(event) { return event }
    }
    return nil
}

@Suite struct FilePairedDeviceStoreTests {
    func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "belfry-tests-\(UUID().uuidString)/paired.json")
    }

    @Test func persistsDevicesAcrossLoads() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try FilePairedDeviceStore(url: url)
        #expect(store.all().isEmpty)
        let pin = KeyPin(publicKeyBytes: Data("a".utf8))
        let device = PairedDevice(pin: pin, name: "MacBook", pairedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
                                  permissions: [.controlOwn])
        try store.save(device)
        try store.save(PairedDevice(pin: KeyPin(publicKeyBytes: Data("b".utf8)), name: "iMac", pairedAt: Date()))

        let reloaded = try FilePairedDeviceStore(url: url)
        #expect(reloaded.device(for: pin) == device)
        #expect(reloaded.all().count == 2)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        #expect((folder[.posixPermissions] as? Int) == 0o700)

        try reloaded.remove(pin)
        #expect(try FilePairedDeviceStore(url: url).device(for: pin) == nil)
    }

    @Test func refusesAnUnreadableFileRatherThanForgettingEveryone() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        #expect(throws: FilePairedDeviceStore.Error.self) { try FilePairedDeviceStore(url: url) }
        #expect(try Data(contentsOf: url) == Data("not json".utf8))
    }

    @Test func aFileWithoutReadPermissionThrowsAndIsNeverReplaced() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let pin = KeyPin(publicKeyBytes: Data("a".utf8))
        try FilePairedDeviceStore(url: url).save(PairedDevice(pin: pin, name: "MacBook", pairedAt: Date()))
        let before = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }

        #expect(throws: FilePairedDeviceStore.Error.self) { try FilePairedDeviceStore(url: url) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == before)
        #expect(try FilePairedDeviceStore(url: url).device(for: pin)?.name == "MacBook")
    }

    @Test func aFolderInPlaceOfTheFileThrows() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(throws: FilePairedDeviceStore.Error.self) { try FilePairedDeviceStore(url: url) }
    }

    @Test func aFailedWriteThrowsAndLeavesTheStoreUnchanged() throws {
        let url = temporaryURL()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try FilePairedDeviceStore(url: url)
        let kept = PairedDevice(pin: KeyPin(publicKeyBytes: Data("a".utf8)), name: "MacBook",
                                pairedAt: Date(timeIntervalSinceReferenceDate: 800_000_000))
        try store.save(kept)
        let before = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        let added = PairedDevice(pin: KeyPin(publicKeyBytes: Data("b".utf8)), name: "iMac", pairedAt: Date())
        #expect(throws: FilePairedDeviceStore.Error.self) { try store.save(added) }
        var renamed = kept
        renamed.name = "Renamed"
        #expect(throws: FilePairedDeviceStore.Error.self) { try store.save(renamed) }
        #expect(throws: FilePairedDeviceStore.Error.self) { try store.remove(kept.pin) }
        #expect(store.all() == [kept])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try Data(contentsOf: url) == before)
        #expect(try FilePairedDeviceStore(url: url).all() == [kept])
    }
}

/// A store whose writes always fail, as when the disk is full or the folder read-only.
final class UnwritablePairedDeviceStore: PairedDeviceStore, @unchecked Sendable {
    struct WriteFailed: Error {}
    let base: InMemoryPairedDeviceStore

    init(_ devices: [PairedDevice] = []) { base = InMemoryPairedDeviceStore(devices) }

    func device(for pin: KeyPin) -> PairedDevice? { base.device(for: pin) }
    func all() -> [PairedDevice] { base.all() }
    func save(_ device: PairedDevice) throws { throw WriteFailed() }
    func remove(_ pin: KeyPin) throws { throw WriteFailed() }
}

/// A BelfryServer on loopback, cleartext or TLS, with a pairing coordinator.
struct PairingServer {
    let port: UInt16
    let tls: Bool
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>

    static func start(_ server: BelfryServer) async throws -> PairingServer {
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
        return PairingServer(port: port, tls: server.configuration.identity != nil, stop: stop, task: task)
    }

    var url: URL { URL(string: "\(tls ? "https" : "http")://127.0.0.1:\(port)")! }

    func shutdown() async throws {
        stop.yield()
        stop.finish()
        try await task.value
    }
}

@Suite(.timeLimit(.minutes(1))) struct PairingEndToEndTests {
    func makeServer(identity: DeviceIdentity, devices: any PairedDeviceStore, tls: Bool,
                    pairing: PairingCoordinator?, account: AccountBinding? = nil) throws -> BelfryServer {
        let info = ServerInfo(name: "mini", serverVersion: "test", keyHash: identity.pin.hex)
        return BelfryServer(configuration: tls ? try .init(identity: identity, info: info) : .init(info: info),
                            provider: EchoProvider(), devices: devices, pairing: pairing, account: account)
    }

    @Test func pairsANewDeviceOverTLSAndItIsThenUsable() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices,
                                             serverPublicKey: serverIdentity.publicKeyBytes)
        await coordinator.open()
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: coordinator))
        do {
            // While the window is open an unknown key gets through the handshake, but only to
            // info and pairing.
            let early = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            #expect(try await early.info().keyHash == serverIdentity.pin.hex)
            let notPaired = BelfryClientError.http(status: 409, message: "not permitted: this device is not paired", code: BelfryErrorCode.notPermitted)
            await #expect(throws: notPaired) { _ = try await early.terminals() }
            await #expect(throws: notPaired) { _ = try await early.device() }
            await #expect(throws: notPaired) { _ = try await early.create(CreateTerminalRequest()) }
            let refused = FrameReader(early.stream("any", role: .observer))
            #expect(try await refused.next() == .error("not permitted: this device is not paired"))
            // A connection without a client certificate is still refused.
            let anonymous = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: nil)
            await #expect(throws: (any Error).self) { _ = try await anonymous.info() }

            let pairing = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            let server = try await pairing.submit(pin: try #require(await coordinator.currentPIN))
            #expect(server.pin == serverIdentity.pin)
            #expect(await coordinator.isOpen == false)

            // Paired, the same key lists, creates and streams; the device is told apart by its key.
            let client = BelfryClient(baseURL: running.url, serverPin: server.pin, identity: clientIdentity)
            let device = try await client.device()
            #expect(device.deviceName == "MacBook" && device.keyHash == clientIdentity.pin.hex)
            #expect(device.permissions == ["controlOwn", "observeOthers", "logs"])
            let created = try await client.create(CreateTerminalRequest(command: "echo"))
            #expect(created.creator == .device(name: "MacBook", keyHash: clientIdentity.pin.hex))
            #expect(try await client.terminals().map(\.id) == [created.id])
            let stream = client.stream(created.id, role: .controller)
            let frames = FrameReader(stream)
            #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await frames.next() == .replayEnd)
            _ = try await frames.next()
            try await stream.send(.input(Data("hi".utf8)))
            #expect(try await frames.next() == .output(Data("hi".utf8)))

            // The window closed with the pairing, so another unknown key fails the handshake.
            let late = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin,
                                    identity: try DeviceIdentity.ephemeral(name: "late"))
            await #expect(throws: (any Error).self) { _ = try await late.info() }
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func anUnknownKeyIsRefusedWhileTheWindowIsClosed() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices,
                                             serverPublicKey: serverIdentity.publicKeyBytes)
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: coordinator))
        do {
            await #expect(throws: BelfryPINPairingError.notOpen) {
                _ = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            }
            let client = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            await #expect(throws: (any Error).self) { _ = try await client.info() }
            #expect(devices.all().isEmpty)
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func unpairingDropsLiveStreamsAndTheNextHandshake() async throws {
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let devices = InMemoryPairedDeviceStore([PairedDevice(pin: clientIdentity.pin, name: "MacBook", pairedAt: Date())])
        let server = try makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: nil)
        let running = try await PairingServer.start(server)
        do {
            let setup = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            let created = try await setup.create(CreateTerminalRequest(command: "echo"))
            let streaming = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            let stream = streaming.stream(created.id, role: .controller)
            let frames = FrameReader(stream)
            #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await frames.next() == .replayEnd)
            _ = try await frames.next()
            #expect(server.liveStreams.count == 1)

            #expect(try server.unpair(clientIdentity.pin) == 1)
            #expect(devices.device(for: clientIdentity.pin) == nil)
            await #expect(throws: (any Error).self) {
                while true { _ = try await frames.next() }
            }
            let fresh = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            await #expect(throws: (any Error).self) { try await fresh.info() }
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }
}
#endif
