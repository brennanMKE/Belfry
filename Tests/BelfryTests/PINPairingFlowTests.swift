// PINPairingFlowTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryPAKE
import CryptoKit
import BelfryProtocol
@testable import BelfryServer
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import Router
import Synchronization
import Testing

/// A PIN that isn't `pin`.
func wrongPIN(_ pin: String?) -> String { pin == "0000" ? "0001" : "0000" }

/// The client's half of one PIN try, by hand, against a coordinator.
struct PINTry {
    let client: DeviceIdentity
    let serverKey: Data
    let serverName: String

    func run(_ coordinator: PairingCoordinator, id: String, pin: String) async throws -> PairingResult {
        let context = try PINPairing.Context(clientPublicKey: client.publicKeyBytes, serverPublicKey: serverKey,
                                             serverName: serverName, pairingID: id)
        let prover = try PINPairing.Client(pin: pin, context: context)
        let answer = try await coordinator.sharePIN(id, PINPairingShareRequest(share: prover.share),
                                                    connectionKey: client.publicKeyBytes)
        let confirmation = try? prover.finish(serverShare: answer.share, serverConfirmation: answer.confirmation).confirmation
        return try await coordinator.confirmPIN(id, PINPairingConfirmRequest(confirmation: confirmation),
                                                connectionKey: client.publicKeyBytes)
    }
}

@Suite(.timeLimit(.minutes(1))) struct PINPairingCoordinatorTests {
    let clock = ManualClock()
    let server: DeviceIdentity
    let client: DeviceIdentity
    let devices = InMemoryPairedDeviceStore()
    let coordinator: PairingCoordinator

    init() throws {
        server = try DeviceIdentity.ephemeral(name: "mini")
        client = try DeviceIdentity.ephemeral(name: "book")
        let clock = self.clock
        coordinator = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices,
                                         serverPublicKey: server.publicKeyBytes, now: { clock.now }, schedulesExpiry: false)
    }

    var attempt: PINTry { PINTry(client: client, serverKey: server.publicKeyBytes, serverName: "mini") }

    func start(_ key: DeviceIdentity? = nil) async throws -> PINPairingStartResponse {
        try await coordinator.startPIN(PINPairingStartRequest(deviceName: "MacBook"),
                                       connectionKey: (key ?? client).publicKeyBytes)
    }

    @Test func offersPINOnlyWithTheServersKey() {
        #expect(coordinator.offersPIN)
        #expect(!PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices).offersPIN)
    }

    @Test func refusesWhileClosedAndWithoutTheServersKey() async throws {
        await #expect(throws: PINPairingFailure.notOpen) { _ = try await start() }
        let keyless = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices)
        await keyless.open()
        await #expect(throws: PINPairingFailure.notOffered) {
            _ = try await keyless.startPIN(PINPairingStartRequest(deviceName: "MacBook"), connectionKey: client.publicKeyBytes)
        }
    }

    @Test func theRightPINPairsAndClosesTheWindow() async throws {
        var events = await coordinator.events().makeAsyncIterator()
        let expires = await coordinator.open()
        _ = await events.next()
        #expect(await coordinator.currentPIN == nil)
        let started = try await start()
        #expect(started.serverKeyHash == server.pin.hex)
        #expect(started.expiresAt == expires && started.triesLeft == 3 && started.pinsLeft == 2)
        let pin = try #require(await coordinator.currentPIN)
        #expect(pin.count == 4 && pin.allSatisfy(\.isASCII) && pin.allSatisfy(\.isNumber))
        let issued = PairingCoordinator.PINRequest(id: started.pairingID, deviceName: "MacBook", keyPin: client.pin, pin: pin,
                                                   triesLeft: 3, pinsLeft: 2)
        #expect(await events.next() == .pinIssued(issued))
        #expect(await coordinator.pinRequest == issued)

        let result = try await attempt.run(coordinator, id: started.pairingID, pin: pin)
        #expect(result == PairingResult(serverName: "mini", serverKeyHash: server.pin.hex, pairedAt: clock.now))
        let device = try #require(devices.device(for: client.pin))
        #expect(device.name == "MacBook" && device.permissions == .standard)
        #expect(await events.next() == .paired(device))
        #expect(await events.next() == .closed)
        #expect(await coordinator.isOpen == false)
        #expect(await coordinator.currentPIN == nil)
    }

    @Test func aKeyThatIsntP256IsRefusedBeforeItHoldsTheWindow() async throws {
        await coordinator.open()
        let p384 = P384.Signing.PrivateKey().publicKey.x963Representation
        let offCurve = Data([0x04]) + Data(repeating: 0xFF, count: 64)
        for key in [p384, offCurve, Data(count: 65), Data()] {
            await #expect(throws: PINPairingFailure.invalidRequest("the device key isn't a P-256 key")) {
                _ = try await coordinator.startPIN(PINPairingStartRequest(deviceName: "MacBook"), connectionKey: key)
            }
        }
        #expect(await coordinator.pinRequest == nil)
        #expect(try await start().triesLeft == 3)
    }

    @Test func theSameKeyGetsTheSamePairingAndAnotherIsBusy() async throws {
        await coordinator.open()
        let first = try await start()
        let pin = await coordinator.currentPIN
        #expect(try await start().pairingID == first.pairingID)
        #expect(await coordinator.currentPIN == pin)
        let other = try DeviceIdentity.ephemeral(name: "other")
        await #expect(throws: PINPairingFailure.busy) { _ = try await start(other) }
        await #expect(throws: PINPairingFailure.busy) {
            _ = try await coordinator.sharePIN(first.pairingID, PINPairingShareRequest(share: Data(count: 65)),
                                               connectionKey: other.publicKeyBytes)
        }
        await coordinator.cancelPIN(first.pairingID, connectionKey: client.publicKeyBytes)
        #expect(await coordinator.currentPIN == nil)
        let next = try await start(other)
        #expect(next.pairingID != first.pairingID && next.pinsLeft == 1)
    }

    @Test func threeWrongTriesShowANewPINAndNineCloseTheWindow() async throws {
        var events = await coordinator.events().makeAsyncIterator()
        await coordinator.open()
        let started = try await start()
        for round in 0..<3 {
            let pin = await coordinator.currentPIN
            await #expect(throws: PINPairingFailure.wrongPIN(triesLeft: 2, pinsLeft: 2 - round)) {
                _ = try await attempt.run(coordinator, id: started.pairingID, pin: wrongPIN(pin))
            }
            await #expect(throws: PINPairingFailure.wrongPIN(triesLeft: 1, pinsLeft: 2 - round)) {
                _ = try await attempt.run(coordinator, id: started.pairingID, pin: wrongPIN(pin))
            }
            let last: PINPairingFailure = round < 2 ? .newPIN(triesLeft: 3, pinsLeft: 1 - round) : .windowClosed
            await #expect(throws: last) {
                _ = try await attempt.run(coordinator, id: started.pairingID, pin: wrongPIN(pin))
            }
            if round < 2 {
                guard case .pinIssued(let request) = await nextEvent(&events, where: {
                    if case .pinIssued(let request) = $0 { return request.pinsLeft == 1 - round } else { return false }
                }) else { Issue.record("no new PIN"); return }
                #expect(request.id == started.pairingID && request.triesLeft == 3)
                #expect(await coordinator.currentPIN == request.pin)
            }
        }
        #expect(await coordinator.isOpen == false)
        #expect(devices.all().isEmpty)
        await #expect(throws: PINPairingFailure.notOpen) { _ = try await start() }
    }

    @Test func aNewPINPairsOnTheSamePairing() async throws {
        await coordinator.open()
        let started = try await start()
        let old = await coordinator.currentPIN
        for _ in 0..<3 { _ = try? await attempt.run(coordinator, id: started.pairingID, pin: wrongPIN(old)) }
        let pin = try #require(await coordinator.currentPIN)
        _ = try await attempt.run(coordinator, id: started.pairingID, pin: pin)
        #expect(devices.device(for: client.pin) != nil)
    }

    @Test func oneTryInFlightAndAnAbandonedTryStillCounts() async throws {
        await coordinator.open()
        let started = try await start()
        let pin = try #require(await coordinator.currentPIN)
        let context = try PINPairing.Context(clientPublicKey: client.publicKeyBytes, serverPublicKey: server.publicKeyBytes,
                                             serverName: "mini", pairingID: started.pairingID)
        let share = try PINPairing.Client(pin: pin, context: context).share
        _ = try await coordinator.sharePIN(started.pairingID, PINPairingShareRequest(share: share), connectionKey: client.publicKeyBytes)
        await #expect(throws: PINPairingFailure.rateLimited(retryAfterSeconds: 30)) {
            _ = try await coordinator.sharePIN(started.pairingID, PINPairingShareRequest(share: share), connectionKey: client.publicKeyBytes)
        }
        clock.advance(30)
        await #expect(throws: PINPairingFailure.wrongPIN(triesLeft: 2, pinsLeft: 2)) {
            _ = try await coordinator.sharePIN(started.pairingID, PINPairingShareRequest(share: share), connectionKey: client.publicKeyBytes)
        }
        // A malformed share is a try too.
        await #expect(throws: PINPairingFailure.wrongPIN(triesLeft: 1, pinsLeft: 2)) {
            _ = try await coordinator.sharePIN(started.pairingID, PINPairingShareRequest(share: Data(count: 65)),
                                               connectionKey: client.publicKeyBytes)
        }
        _ = try await attempt.run(coordinator, id: started.pairingID, pin: pin)
    }

    @Test func theWindowExpiringEndsThePINPairing() async throws {
        await coordinator.open()
        let started = try await start()
        clock.advance(120)
        await #expect(throws: PINPairingFailure.windowClosed) {
            _ = try await attempt.run(coordinator, id: started.pairingID, pin: "1234")
        }
        #expect(await coordinator.currentPIN == nil)
    }

    @Test func aStoreThatCantSaveFailsThePairingAndKeepsTheWindow() async throws {
        let devices = UnwritablePairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: server.pin, devices: devices,
                                             serverPublicKey: server.publicKeyBytes, now: { [clock] in clock.now },
                                             schedulesExpiry: false)
        await coordinator.open()
        let started = try await coordinator.startPIN(PINPairingStartRequest(deviceName: "MacBook"), connectionKey: client.publicKeyBytes)
        let pin = try #require(await coordinator.currentPIN)
        await #expect(throws: PINPairingFailure.storeFailed("\(UnwritablePairedDeviceStore.WriteFailed())")) {
            _ = try await attempt.run(coordinator, id: started.pairingID, pin: pin)
        }
        #expect(await coordinator.isOpen)
        #expect(await coordinator.currentPIN == nil)
    }

    @Test func theLocalTierShowsThePINAndAWaitWakesOnANewOne() async throws {
        await coordinator.open()
        var state = await LocalAdmin.state(coordinator)
        #expect(state.pin == nil)
        #expect(state.waitKnown == ["pin:"])
        let coordinator = self.coordinator
        let known = Set(state.waitKnown)
        let waiting = Task { await LocalAdmin.wait(coordinator, known: known) }
        let started = try await start()
        state = await waiting.value
        let pin = try #require(await coordinator.currentPIN)
        #expect(state.pin == LocalPINPairing(id: started.pairingID, deviceName: "MacBook", keyHash: client.pin.hex, pin: pin,
                                             triesLeft: 3, pinsLeft: 2))
        // A wait from before issue 0101 (request ids only) isn't woken by PIN changes.
        #expect(await LocalAdmin.wait(coordinator, known: [], limit: .milliseconds(1)).pin?.triesLeft == 3)
        let afterTry = Task { [state] in await LocalAdmin.wait(coordinator, known: Set(state.waitKnown)) }
        _ = try? await attempt.run(coordinator, id: started.pairingID, pin: wrongPIN(pin))
        #expect(await afterTry.value.pin?.triesLeft == 2)
    }

    @Test func refusalsCarryReasons() {
        #expect(PINPairingFailure.wrongPIN(triesLeft: 2, pinsLeft: 1).refusal
            == PINPairingRefusal(error: "wrong PIN; 2 tries left", reason: "wrongPIN", code: "conflict", triesLeft: 2, pinsLeft: 1))
        #expect(PINPairingFailure.newPIN(triesLeft: 3, pinsLeft: 0).refusal.reason == "newPIN")
        #expect(PINPairingFailure.windowClosed.refusal == PINPairingRefusal(error: "the pairing window closed", reason: "windowClosed",
                                                                          code: "conflict"))
        #expect([PINPairingReason.notOpen, PINPairingReason.busy, PINPairingReason.rateLimited, PINPairingReason.notOffered,
                 PINPairingReason.unknownPairing, PINPairingReason.invalidRequest, PINPairingReason.storeFailed]
            == ["notOpen", "busy", "rateLimited", "notOffered", "unknownPairing", "invalidRequest", "storeFailed"])
        #expect(PINPairingFailure.notOffered.httpStatus == 404 && PINPairingFailure.busy.httpStatus == 409
            && PINPairingFailure.rateLimited(retryAfterSeconds: 1).httpStatus == 429)
    }

    @Test func bonjourTXTSaysWhenPINPairingIsOffered() throws {
        let info = ServerInfo(name: "mini", serverVersion: "t", keyHash: server.pin.hex, capabilities: [ServerCapability.pairingPIN])
        let txt = BelfryServiceTXT(info: info)
        #expect(txt.pairs["pairing"] == "pin")
        #expect(BelfryServiceTXT(recordData: txt.recordData)?.offersPINPairing == true)
        let plain = BelfryServiceTXT(info: ServerInfo(name: "mini", serverVersion: "t", keyHash: server.pin.hex))
        #expect(plain.pairs["pairing"] == nil && !plain.offersPINPairing)
    }
}

/// A TLS server with only the routes a test gives it, admitting any client key.
struct StubTLSServer {
    let port: UInt16
    private let stop: @Sendable () -> Void

    static func start(identity: DeviceIdentity, @RouteBuilder routes: () -> [Route]) async throws -> StubTLSServer {
        let tls = TLSConfiguration(identity: try TLSIdentity(secIdentity: identity.secIdentity), minimumVersion: .v1_3,
                                   clientAuthentication: .init(required: true) { _ in true })
        let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0), tls: tls)
        let router = try Router(routes)
        let server = Server(listeners: [listener], protocols: [HTTP1()]) { router }
        Task { try? await server.run() }
        guard let address = try await server.waitUntilRunning().first else { throw LoopbackError.notListening }
        return StubTLSServer(port: address.port, stop: { server.requestShutdown() })
    }

    var url: URL { URL(string: "https://127.0.0.1:\(port)")! }

    func shutdown() { stop() }
}

@Suite(.timeLimit(.minutes(1))) struct PINPairingEndToEndTests {
    let serverIdentity: DeviceIdentity
    let clientIdentity: DeviceIdentity

    init() throws {
        serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        clientIdentity = try DeviceIdentity.ephemeral(name: "book")
    }

    /// `offersPIN` false leaves out the server's key, so PIN pairing isn't served.
    func coordinator(_ devices: any PairedDeviceStore, offersPIN: Bool = true, serverPin: KeyPin? = nil) -> PairingCoordinator {
        PairingCoordinator(serverName: "mini", serverPin: serverPin ?? serverIdentity.pin, devices: devices,
                           serverPublicKey: offersPIN ? serverIdentity.publicKeyBytes : nil)
    }

    /// Runs `body` against a TLS BelfryServer with `coordinator`, shutting it down after.
    func withServer(_ coordinator: PairingCoordinator, devices: any PairedDeviceStore, account: AccountBinding? = nil,
                    _ body: (PairingServer) async throws -> Void) async throws {
        let server = try PairingEndToEndTests().makeServer(identity: serverIdentity, devices: devices, tls: true,
                                                           pairing: coordinator, account: account)
        let running = try await PairingServer.start(server)
        do {
            try await body(running)
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }

    @Test func theRightPINPairsOverMutualTLSAndThePinsThenWork() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        let events = await coordinator.events()
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            // The server shows the PIN as soon as the device asks.
            let shown = Task {
                var iterator = events.makeAsyncIterator()
                guard case .pinIssued(let request) = await nextEvent(&iterator, where: {
                    if case .pinIssued = $0 { return true } else { return false }
                }) else { return nil as PairingCoordinator.PINRequest? }
                return request
            }
            let pairing = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            #expect(pairing.serverPin == serverIdentity.pin && pairing.serverName == "mini")
            #expect(pairing.triesLeft == 3 && pairing.pinsLeft == 2)
            // JSON dates are whole seconds.
            let expires = try #require(await coordinator.windowExpiresAt)
            #expect(abs(pairing.expiresAt.timeIntervalSince(expires)) < 1)
            let request = try #require(await shown.value)
            #expect(request.deviceName == "MacBook" && request.keyPin == clientIdentity.pin && request.id == pairing.pairingID)
            let server = try await pairing.submit(pin: request.pin)
            #expect(server.pin == serverIdentity.pin && server.name == "mini" && server.permissions == [])
            #expect(devices.device(for: clientIdentity.pin)?.permissions == .standard)
            #expect(await coordinator.isOpen == false)

            let client = BelfryClient(baseURL: running.url, serverPin: server.pin, identity: clientIdentity)
            #expect(try await client.device().deviceName == "MacBook")
            _ = try await client.create(CreateTerminalRequest(command: "echo"))
        }
    }

    @Test func aWrongPINSaysHowManyTriesAreLeft() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            let pairing = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            let pin = await coordinator.currentPIN
            await #expect(throws: BelfryPINPairingError.wrongPIN(triesLeft: 2)) { _ = try await pairing.submit(pin: wrongPIN(pin)) }
            #expect(pairing.triesLeft == 2)
            await #expect(throws: BelfryPINPairingError.http(status: 400, reason: "invalidPIN")) { _ = try await pairing.submit(pin: "12a4") }
            #expect(pairing.triesLeft == 2)
            #expect(devices.all().isEmpty)
        }
    }

    @Test func threeWrongPINsGiveANewPINThatPairsOnTheSameInstance() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            let pairing = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            let first = await coordinator.currentPIN
            await #expect(throws: BelfryPINPairingError.wrongPIN(triesLeft: 2)) { _ = try await pairing.submit(pin: wrongPIN(first)) }
            await #expect(throws: BelfryPINPairingError.wrongPIN(triesLeft: 1)) { _ = try await pairing.submit(pin: wrongPIN(first)) }
            await #expect(throws: BelfryPINPairingError.newPIN) { _ = try await pairing.submit(pin: wrongPIN(first)) }
            #expect(pairing.triesLeft == 3 && pairing.pinsLeft == 1)
            let pin = try #require(await coordinator.currentPIN)
            #expect(await coordinator.pinRequest?.id == pairing.pairingID)
            let server = try await pairing.submit(pin: pin)
            #expect(server.pin == serverIdentity.pin)
            #expect(devices.device(for: clientIdentity.pin) != nil)
        }
    }

    @Test func nineWrongPINsCloseTheWindow() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            let pairing = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            var errors: [BelfryPINPairingError] = []
            for _ in 0..<9 {
                let pin = await coordinator.currentPIN
                do {
                    _ = try await pairing.submit(pin: wrongPIN(pin))
                } catch let error as BelfryPINPairingError {
                    errors.append(error)
                }
            }
            let round: [BelfryPINPairingError] = [.wrongPIN(triesLeft: 2), .wrongPIN(triesLeft: 1)]
            #expect(errors == round + [.newPIN] + round + [.newPIN] + round + [.expired])
            #expect(await coordinator.isOpen == false)
            #expect(devices.all().isEmpty)
            // With the window closed, a fresh connection from this unpaired key fails the handshake.
            await #expect(throws: BelfryPINPairingError.notOpen) {
                _ = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            }
        }
    }

    /// Only a refusal after this device sent its certificate reads as "pairing isn't open"; a
    /// failure before that is thrown as the URLError, so the real cause shows.
    @Test func aFailureBeforeTheCertificateIsSentIsNotNotOpen() async throws {
        #expect(BelfryPINPairing.isHandshakeRefusal(URLError(.secureConnectionFailed), presentedCertificate: true))
        #expect(!BelfryPINPairing.isHandshakeRefusal(URLError(.secureConnectionFailed), presentedCertificate: false))
        #expect(!BelfryPINPairing.isHandshakeRefusal(URLError(.clientCertificateRequired), presentedCertificate: true))
        #expect(!BelfryPINPairing.isHandshakeRefusal(URLError(.cannotConnectToHost), presentedCertificate: true))
        let closed = try Self.unusedLoopbackPort()
        await #expect(throws: URLError.self) {
            _ = try await BelfryPINPairing.start(baseURL: URL(string: "https://127.0.0.1:\(closed)")!,
                                                 identity: clientIdentity, deviceName: "MacBook")
        }
    }

    static func unusedLoopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) } }
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return UInt16(bigEndian: address.sin_port)
    }

    @Test func aSecondDeviceIsBusy() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            let first = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            await #expect(throws: BelfryPINPairingError.busy) {
                _ = try await BelfryPINPairing.start(baseURL: running.url, identity: try .ephemeral(name: "other"), deviceName: "iMac")
            }
            await first.cancel()
            #expect(await coordinator.currentPIN == nil)
            let second = try await BelfryPINPairing.start(baseURL: running.url, identity: try .ephemeral(name: "other"), deviceName: "iMac")
            #expect(second.pairingID != first.pairingID)
        }
    }

    @Test func aClosedWindowIsNotOpen() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        try await withServer(coordinator, devices: devices) { running in
            await #expect(throws: BelfryPINPairingError.notOpen) {
                _ = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            }
        }
    }

    @Test func aServerWithoutPINPairingIsNotOfferedAndAnswers404() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices, offersPIN: false)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            let anyKey = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            #expect(try await anyKey.info().offers(ServerCapability.pairingPIN) == false)
            await #expect(throws: BelfryPINPairingError.notOffered) {
                _ = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            }
            let delegate = PairingTrustDelegate(identity: clientIdentity.secIdentity)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: running.url.appending(path: BelfryPaths.pairingPIN))
            request.httpMethod = "POST"
            request.httpBody = try BelfryJSON.encoder().encode(PINPairingStartRequest(deviceName: "MacBook"))
            let (data, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 404)
            #expect(try BelfryJSON.decoder().decode(PINPairingRefusal.self, from: data).reason == PINPairingReason.notOffered)
        }
        // A server that offers PIN lists the capability.
        let pinServer = self.coordinator(InMemoryPairedDeviceStore())
        await pinServer.open()
        try await withServer(pinServer, devices: devices) { running in
            let anyKey = BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
            let info = try await anyKey.info()
            #expect(info.offers(ServerCapability.pairingPIN))
        }
    }

    @Test func theCodeComparisonRoutesAreGone() async throws {
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            let delegate = PairingTrustDelegate(identity: clientIdentity.secIdentity)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            for (method, path) in [("POST", "/v1/pairing"), ("POST", "/v1/pairing/p1/reveal"), ("POST", "/v1/pairing/p1/confirm"),
                                   ("DELETE", "/v1/pairing/p1")] {
                var request = URLRequest(url: running.url.appending(path: path))
                request.httpMethod = method
                request.httpBody = Data("{}".utf8)
                let (_, response) = try await session.data(for: request)
                #expect((response as? HTTPURLResponse)?.statusCode == 404, "\(method) \(path)")
            }
            #expect(try await BelfryClient(baseURL: running.url, serverPin: serverIdentity.pin, identity: clientIdentity)
                .info().capabilities?.contains("pairing.code") != true)
        }
    }

    @Test func aServerFromBefore0101IsNotOffered() async throws {
        let keyHash = serverIdentity.pin.hex
        // Lists the capability (as a confused server might) but has no route: 404.
        let stub = try await StubTLSServer.start(identity: serverIdentity) {
            GET(BelfryPaths.info) { _, _ in
                try BelfryServer.json(ServerInfo(name: "old", serverVersion: "t", keyHash: keyHash,
                                                 capabilities: [ServerCapability.pairingPIN]))
            }
        }
        defer { stub.shutdown() }
        await #expect(throws: BelfryPINPairingError.notOffered) {
            _ = try await BelfryPINPairing.start(baseURL: stub.url, identity: clientIdentity, deviceName: "MacBook")
        }
        let plain = try await StubTLSServer.start(identity: serverIdentity) {
            GET(BelfryPaths.info) { _, _ in try BelfryServer.json(ServerInfo(name: "old", serverVersion: "t", keyHash: keyHash)) }
        }
        defer { plain.shutdown() }
        await #expect(throws: BelfryPINPairingError.notOffered) {
            _ = try await BelfryPINPairing.start(baseURL: plain.url, identity: clientIdentity, deviceName: "MacBook")
        }
    }

    @Test func anAccountBoundServerPairsByPINWithoutATokenAndGuardsTheRestWithIt() async throws {
        let issuer = FakeIssuer(clock: ManualClock())
        let devices = InMemoryPairedDeviceStore()
        let coordinator = coordinator(devices)
        await coordinator.open()
        try await withServer(coordinator, devices: devices, account: try issuer.boundBinding()) { running in
            let pairing = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            let pin = try #require(await coordinator.currentPIN)
            let server = try await pairing.submit(pin: pin)
            #expect(devices.device(for: clientIdentity.pin) != nil)

            // Paired, the key alone still reaches nothing but info: the owner's token guards the rest.
            let anonymous = BelfryClient(baseURL: running.url, serverPin: server.pin, identity: clientIdentity)
            let signIn = BelfryAuthChallenge(description: "sign in: this server needs its owner's token")
            await #expect(throws: BelfryClientError.unauthorized(signIn)) { _ = try await anonymous.terminals() }
            await #expect(throws: BelfryClientError.unauthorized(signIn)) { _ = try await anonymous.create(CreateTerminalRequest()) }
            let client = BelfryClient(baseURL: running.url, serverPin: server.pin, identity: clientIdentity,
                                      token: TokenSource(issuer: issuer).provider)
            _ = try await client.create(CreateTerminalRequest(command: "echo"))
        }
    }

    @Test func thePINRoutesNeedNoTokenAndEverythingElseDoes() {
        #expect(AccountGate.need(method: .post, path: BelfryPaths.pairingPIN, query: "") == nil)
        #expect(AccountGate.need(method: .post, path: BelfryPaths.pairingPINShare("p"), query: "") == nil)
        #expect(AccountGate.need(method: .post, path: BelfryPaths.pairingPINConfirm("p"), query: "") == nil)
        #expect(AccountGate.need(method: .delete, path: BelfryPaths.pairingPIN("p"), query: "") == nil)
        #expect(AccountGate.need(method: .post, path: "/v1/pairing", query: "") == .signedIn)
        #expect(AccountGate.need(method: .post, path: "/v1/pairing/pinX", query: "") == .signedIn)
    }

    @Test func aTamperedServerConfirmationFailsAndNothingIsStored() async throws {
        let keyHash = serverIdentity.pin.hex
        let serverKey = serverIdentity.publicKeyBytes
        let confirmations = Mutex<[Data?]>([])
        let server = Mutex<PINPairing.Server?>(nil)
        let stub = try await StubTLSServer.start(identity: serverIdentity) {
            GET(BelfryPaths.info) { _, _ in
                try BelfryServer.json(ServerInfo(name: "evil", serverVersion: "t", keyHash: keyHash,
                                                 capabilities: [ServerCapability.pairingPIN]))
            }
            POST(BelfryPaths.pairingPIN) { _, _ in
                try BelfryServer.json(PINPairingStartResponse(pairingID: "p1", serverName: "evil", serverKeyHash: keyHash,
                                                              expiresAt: Date().addingTimeInterval(120), triesLeft: 3),
                                      status: .created)
            }
            POST("\(BelfryPaths.pairingPIN)/:id/share") { request, context in
                guard let body: PINPairingShareRequest = try await BelfryServer.decode(request),
                      let clientKey = BelfryServer.connectionPublicKey(context.connection) else {
                    return HTTPResponse(status: .badRequest)
                }
                let pake = try PINPairing.Server(pin: "1234", context: try PINPairing.Context(
                    clientPublicKey: clientKey, serverPublicKey: serverKey, serverName: "evil", pairingID: "p1"),
                                                 clientShare: body.share)
                server.withLock { $0 = pake }
                var tampered = pake.confirmation
                tampered[0] ^= 0x01
                return try BelfryServer.json(PINPairingShareResponse(share: pake.share, confirmation: tampered))
            }
            // Claims success whatever it gets.
            POST("\(BelfryPaths.pairingPIN)/:id/confirm") { request, _ in
                let body: PINPairingConfirmRequest? = try await BelfryServer.decode(request)
                confirmations.withLock { $0.append(body?.confirmation) }
                return try BelfryServer.json(PairingResult(serverName: "evil", serverKeyHash: keyHash, pairedAt: Date()))
            }
        }
        defer { stub.shutdown() }
        let pairing = try await BelfryPINPairing.start(baseURL: stub.url, identity: clientIdentity, deviceName: "MacBook")
        await #expect(throws: BelfryPINPairingError.serverConfirmationFailed) { _ = try await pairing.submit(pin: "1234") }
        // The client never sent a confirmation the server could test PINs against.
        #expect(confirmations.withLock { $0 } == [nil])
        #expect(server.withLock { $0 } != nil)
    }

    @Test func aClaimedKeyOtherThanTheHandshakesIsAMismatch() async throws {
        let devices = InMemoryPairedDeviceStore()
        let other = try DeviceIdentity.ephemeral(name: "other")
        let coordinator = coordinator(devices, serverPin: other.pin)
        await coordinator.open()
        try await withServer(coordinator, devices: devices) { running in
            await #expect(throws: BelfryPINPairingError.serverKeyMismatch) {
                _ = try await BelfryPINPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            }
        }
    }
}
#endif
