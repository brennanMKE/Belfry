// PairingTests.swift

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

/// A client's half of the exchange, built by hand so tests can break each step.
struct ClientSide {
    let identity: DeviceIdentity
    let nonce = PairingCode.makeNonce()

    var start: PairingStartRequest {
        PairingStartRequest(deviceName: "MacBook", publicKey: identity.publicKeyBytes,
                            nonceCommitment: PairingCode.commitment(to: nonce))
    }

    func reveal(_ started: PairingStartResponse, signer: DeviceIdentity? = nil) -> PairingRevealRequest {
        let message = PairingCode.proofMessage(serverPin: KeyPin(hex: started.serverKeyHash), clientPin: identity.pin,
                                               serverNonce: started.serverNonce, clientNonce: nonce)
        return PairingRevealRequest(nonce: nonce, signature: PairingCode.sign(message, with: (signer ?? identity).privateKey)!)
    }

    func code(_ started: PairingStartResponse) -> String {
        PairingCode.derive(serverPin: KeyPin(hex: started.serverKeyHash), clientPin: identity.pin,
                           serverNonce: started.serverNonce, clientNonce: nonce)
    }
}

func nextEvent(_ iterator: inout AsyncStream<PairingCoordinator.Event>.AsyncIterator,
               where matches: (PairingCoordinator.Event) -> Bool) async -> PairingCoordinator.Event? {
    while let event = await iterator.next() {
        if matches(event) { return event }
    }
    return nil
}

@Suite(.timeLimit(.minutes(1))) struct PairingCoordinatorTests {
    let clock = ManualClock()
    let server: DeviceIdentity
    let devices = InMemoryPairedDeviceStore()
    let coordinator: PairingCoordinator

    init() throws {
        server = try DeviceIdentity.ephemeral(name: "mini")
        let clock = self.clock
        coordinator = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices,
                                         now: { clock.now }, schedulesExpiry: false)
    }

    @Test func proofSignatureVerifiesOnlyWithTheSigningKey() throws {
        let key = try DeviceIdentity.ephemeral(name: "a")
        let other = try DeviceIdentity.ephemeral(name: "b")
        let message = Data("transcript".utf8)
        let signature = try #require(PairingCode.sign(message, with: key.privateKey))
        #expect(PairingCode.verify(signature, of: message, publicKey: key.publicKeyBytes))
        #expect(!PairingCode.verify(signature, of: message, publicKey: other.publicKeyBytes))
        #expect(!PairingCode.verify(signature, of: Data("other".utf8), publicKey: key.publicKeyBytes))
        #expect(KeyPin(publicKeyBytes: key.publicKeyBytes) == key.pin)
    }

    @Test func refusesToStartWhileClosed() async throws {
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        await #expect(throws: PairingError.notOpen) { try await coordinator.start(client.start, connectionPin: nil) }
    }

    @Test func bothConfirmationsSaveTheDeviceAndCloseTheWindow() async throws {
        var events = await coordinator.events().makeAsyncIterator()
        let opened = await coordinator.open()
        #expect(await events.next() == .opened(expiresAt: opened))
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: client.identity.pin)
        #expect(started.serverKeyHash == server.pin.hex)
        try await coordinator.reveal(started.pairingID, client.reveal(started))

        let request = PairingCoordinator.Request(id: started.pairingID, deviceName: "MacBook",
                                                 pin: client.identity.pin, code: client.code(started))
        #expect(await events.next() == .request(request))
        #expect(await coordinator.requests == [request])
        #expect(try await coordinator.confirm(started.pairingID) == nil)
        #expect(devices.all().isEmpty)

        let result = try await coordinator.clientConfirm(started.pairingID)
        #expect(result == PairingResult(serverName: "mini", serverKeyHash: server.pin.hex, pairedAt: clock.now))
        let device = try #require(devices.device(for: client.identity.pin))
        #expect(device.name == "MacBook")
        #expect(device.permissions == .standard)
        #expect(await events.next() == .paired(device))
        #expect(await events.next() == .closed)
        #expect(await coordinator.isOpen == false)
    }

    @Test func clientWaitsForTheServersUserAndLearnsOfARejection() async throws {
        var events = await coordinator.events().makeAsyncIterator()
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        try await coordinator.reveal(started.pairingID, client.reveal(started))
        let coordinator = self.coordinator
        let waiting = Task { try await coordinator.clientConfirm(started.pairingID) }
        _ = await nextEvent(&events) { $0 == .clientConfirmed(id: started.pairingID) }
        await coordinator.reject(started.pairingID)
        await #expect(throws: PairingError.rejected) { try await waiting.value }
        #expect(await events.next() == .failed(id: started.pairingID, .rejected))
        #expect(devices.all().isEmpty)
    }

    @Test func aStoreThatCantSaveFailsThePairingForBothSides() async throws {
        let devices = UnwritablePairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices,
                                             now: { [clock] in clock.now }, schedulesExpiry: false)
        var events = await coordinator.events().makeAsyncIterator()
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        try await coordinator.reveal(started.pairingID, client.reveal(started))
        let waiting = Task { try await coordinator.clientConfirm(started.pairingID) }
        _ = await nextEvent(&events) { $0 == .clientConfirmed(id: started.pairingID) }

        let failure = PairingError.storeFailed("\(UnwritablePairedDeviceStore.WriteFailed())")
        await #expect(throws: failure) { try await coordinator.confirm(started.pairingID) }
        await #expect(throws: failure) { try await waiting.value }
        #expect(await events.next() == .failed(id: started.pairingID, failure))
        #expect(devices.all().isEmpty)
        #expect(await coordinator.requests.isEmpty)
        #expect(await coordinator.isOpen)
        await #expect(throws: failure) { try await coordinator.clientConfirm(started.pairingID) }
    }

    @Test func aStoreThatCantSaveFailsTheLastConfirmation() async throws {
        let devices = UnwritablePairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices,
                                             now: { [clock] in clock.now }, schedulesExpiry: false)
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        try await coordinator.reveal(started.pairingID, client.reveal(started))
        #expect(try await coordinator.confirm(started.pairingID) == nil)
        await #expect(throws: PairingError.self) { try await coordinator.clientConfirm(started.pairingID) }
        #expect(devices.all().isEmpty)
    }

    @Test func clientWaitsForTheServersUserAndIsPairedOnConfirm() async throws {
        var events = await coordinator.events().makeAsyncIterator()
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        try await coordinator.reveal(started.pairingID, client.reveal(started))
        let coordinator = self.coordinator
        let waiting = Task { try await coordinator.clientConfirm(started.pairingID) }
        _ = await nextEvent(&events) { $0 == .clientConfirmed(id: started.pairingID) }
        let device = try await coordinator.confirm(started.pairingID)
        #expect(device?.pin == client.identity.pin)
        #expect(try await waiting.value.serverKeyHash == server.pin.hex)
    }

    @Test func refusesANonceThatDoesNotMatchItsCommitment() async throws {
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        let other = ClientSide(identity: client.identity)
        await #expect(throws: PairingError.commitmentMismatch) {
            try await coordinator.reveal(started.pairingID, other.reveal(started))
        }
        await #expect(throws: PairingError.commitmentMismatch) { try await coordinator.clientConfirm(started.pairingID) }
    }

    @Test func refusesAClientThatDoesNotHoldTheKey() async throws {
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        let thief = try DeviceIdentity.ephemeral(name: "thief")
        await #expect(throws: PairingError.badSignature) {
            try await coordinator.reveal(started.pairingID, client.reveal(started, signer: thief))
        }
    }

    @Test func refusesAKeyOtherThanTheConnections() async throws {
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let other = try DeviceIdentity.ephemeral(name: "other")
        await #expect(throws: PairingError.keyMismatch) { try await coordinator.start(client.start, connectionPin: other.pin) }
    }

    @Test func limitsAttemptsPerWindow() async throws {
        await coordinator.open()
        for _ in 0..<coordinator.limits.maxAttempts {
            _ = try await coordinator.start(ClientSide(identity: try .ephemeral(name: "book")).start, connectionPin: nil)
        }
        let late = ClientSide(identity: try .ephemeral(name: "book"))
        await #expect(throws: PairingError.tooManyAttempts) { try await coordinator.start(late.start, connectionPin: nil) }
        await coordinator.open()
        _ = try await coordinator.start(late.start, connectionPin: nil)
    }

    @Test func theWindowExpiresAndFailsWaitingClients() async throws {
        var events = await coordinator.events().makeAsyncIterator()
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        let started = try await coordinator.start(client.start, connectionPin: nil)
        try await coordinator.reveal(started.pairingID, client.reveal(started))
        let coordinator = self.coordinator
        let waiting = Task { try await coordinator.clientConfirm(started.pairingID) }
        _ = await nextEvent(&events) { $0 == .clientConfirmed(id: started.pairingID) }

        clock.advance(119)
        await coordinator.expireIfNeeded()
        #expect(await coordinator.isOpen)
        clock.advance(1)
        await coordinator.expireIfNeeded()
        await #expect(throws: PairingError.expired) { try await waiting.value }
        #expect(await nextEvent(&events) { $0 == .closed } == .closed)
        await #expect(throws: PairingError.notOpen) {
            try await coordinator.start(ClientSide(identity: client.identity).start, connectionPin: nil)
        }
    }

    @Test func refusesMalformedRequests() async throws {
        await coordinator.open()
        let client = ClientSide(identity: try .ephemeral(name: "book"))
        var request = client.start
        request.deviceName = "  "
        await #expect(throws: PairingError.self) { try await coordinator.start(request, connectionPin: nil) }
        request = client.start
        request.publicKey = Data(count: 10)
        await #expect(throws: PairingError.self) { try await coordinator.start(request, connectionPin: nil) }
        request = client.start
        request.publicKey = server.publicKeyBytes
        await #expect(throws: PairingError.self) { try await coordinator.start(request, connectionPin: nil) }
    }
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

    /// Answers the next pairing request on the server, after checking its code is `expected`.
    func answer(_ coordinator: PairingCoordinator, events: AsyncStream<PairingCoordinator.Event>,
                accept: Bool) -> Task<String?, any Error> {
        Task {
            var iterator = events.makeAsyncIterator()
            guard case .request(let request) = await nextEvent(&iterator, where: {
                if case .request = $0 { return true } else { return false }
            }) else { return nil }
            if accept { try await coordinator.confirm(request.id) } else { await coordinator.reject(request.id) }
            return request.code
        }
    }

    @Test func pairsOverHTTPAndThePinsThenWorkOverMutualTLS() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let serverDevices = InMemoryPairedDeviceStore()
        let clientServers = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: serverDevices)
        let events = await coordinator.events()
        await coordinator.open()
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: serverDevices, tls: false, pairing: coordinator))
        do {
            let serverSide = answer(coordinator, events: events, accept: true)
            let pairing = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            #expect(pairing.serverPin == serverIdentity.pin)
            #expect(pairing.serverName == "mini")
            let server = try await pairing.confirm()
            #expect(try await serverSide.value == pairing.code)
            #expect(server.pin == serverIdentity.pin)
            #expect(server.permissions == [])
            clientServers.save(server)
            #expect(serverDevices.device(for: clientIdentity.pin)?.name == "MacBook")
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }

        // The pins each side kept are all mutual TLS needs.
        let secure = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: serverDevices, tls: true, pairing: nil))
        do {
            let pinned = try #require(clientServers.all().first)
            let client = BelfryClient(baseURL: secure.url, serverPin: pinned.pin, identity: clientIdentity)
            #expect(try await client.info().keyHash == serverIdentity.pin.hex)
            try await secure.shutdown()
        } catch {
            try? await secure.shutdown()
            throw error
        }
    }

    @Test func aRejectionOnTheServerFailsTheClientsConfirm() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let events = await coordinator.events()
        await coordinator.open()
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: false, pairing: coordinator))
        do {
            let serverSide = answer(coordinator, events: events, accept: false)
            let pairing = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            #expect(try await serverSide.value == pairing.code)
            await #expect(throws: BelfryClientError.http(status: 409, message: "pairing was rejected on the server")) {
                try await pairing.confirm()
            }
            #expect(devices.all().isEmpty)
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func aServerThatCantSaveThePairingFailsTheClientsConfirm() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = UnwritablePairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let events = await coordinator.events()
        await coordinator.open()
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: false, pairing: coordinator))
        do {
            // Whichever confirmation comes last hits the failing store; the client is told either way.
            let serverSide = Task {
                var iterator = events.makeAsyncIterator()
                guard case .request(let request) = await nextEvent(&iterator, where: {
                    if case .request = $0 { return true } else { return false }
                }) else { return }
                _ = try? await coordinator.confirm(request.id)
            }
            let pairing = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            await #expect(throws: BelfryClientError.http(status: 500, message: "the server couldn't save the pairing")) {
                try await pairing.confirm()
            }
            await serverSide.value
            #expect(devices.all().isEmpty)
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func refusesToPairWhileTheWindowIsClosed() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let devices = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: false, pairing: coordinator))
        do {
            await #expect(throws: BelfryClientError.http(status: 409, message: "pairing is not open on this server")) {
                _ = try await BelfryPairing.start(baseURL: running.url, identity: try .ephemeral(name: "book"),
                                                  deviceName: "MacBook")
            }
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func rePairingOverTLSUsesTheKeyFromTheHandshake() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = InMemoryPairedDeviceStore([PairedDevice(pin: clientIdentity.pin, name: "old name", pairedAt: Date(),
                                                              permissions: [.controlOwn])])
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let events = await coordinator.events()
        await coordinator.open()
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: coordinator))
        do {
            let serverSide = answer(coordinator, events: events, accept: true)
            let pairing = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            #expect(pairing.serverPin == serverIdentity.pin)
            _ = try await pairing.confirm()
            #expect(try await serverSide.value == pairing.code)
            let device = try #require(devices.device(for: clientIdentity.pin))
            #expect(device.name == "MacBook")
            #expect(device.permissions == [.controlOwn])
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func pairsANewDeviceOverTLSAndItIsThenUsable() async throws {
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let events = await coordinator.events()
        await coordinator.open()
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: coordinator))
        do {
            // While the window is open an unknown key gets through the handshake, but only to
            // info and pairing.
            let early = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            #expect(try await early.info().keyHash == serverIdentity.pin.hex)
            let notPaired = BelfryClientError.http(status: 409, message: "not permitted: this device is not paired")
            await #expect(throws: notPaired) { _ = try await early.terminals() }
            await #expect(throws: notPaired) { _ = try await early.device() }
            await #expect(throws: notPaired) { _ = try await early.create(CreateTerminalRequest()) }
            let refused = FrameReader(early.stream("any", role: .observer))
            #expect(try await refused.next() == .error("not permitted: this device is not paired"))
            // A connection without a client certificate is still refused.
            let anonymous = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: nil)
            await #expect(throws: (any Error).self) { _ = try await anonymous.info() }

            let serverSide = answer(coordinator, events: events, accept: true)
            let pairing = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            let server = try await pairing.confirm()
            #expect(try await serverSide.value == pairing.code)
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
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let running = try await PairingServer.start(
            try makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: coordinator))
        do {
            await #expect(throws: (any Error).self) {
                _ = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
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
