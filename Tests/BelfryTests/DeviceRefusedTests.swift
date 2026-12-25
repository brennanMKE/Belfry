// DeviceRefusedTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// `BelfryDeviceRefused` (issue 0225): a device the server no longer knows is told apart from a
/// bad network, and only when it got as far as sending its certificate to the pinned server.
@Suite(.timeLimit(.minutes(1))) struct DeviceRefusedTests {
    @Test func theRuleNeedsThePresentedCertificateAndAHandshakeCode() {
        for code: URLError.Code in [.networkConnectionLost, .secureConnectionFailed, .clientCertificateRejected] {
            #expect(HandshakeRefusal.matches(URLError(code), presentedCertificate: true))
            #expect(!HandshakeRefusal.matches(URLError(code), presentedCertificate: false))
        }
        for code: URLError.Code in [.cannotConnectToHost, .timedOut, .clientCertificateRequired, .cancelled,
                                    .serverCertificateUntrusted, .notConnectedToInternet] {
            #expect(!HandshakeRefusal.matches(URLError(code), presentedCertificate: true))
        }
        #expect(BelfryPINPairing.isHandshakeRefusal(URLError(.networkConnectionLost), presentedCertificate: true))
        #expect(!BelfryPINPairing.isHandshakeRefusal(URLError(.networkConnectionLost), presentedCertificate: false))
    }

    @Test func theRefusalReadsAsUnpaired() {
        let refused = BelfryDeviceRefused(code: .secureConnectionFailed)
        #expect(refused == BelfryDeviceRefused(code: .secureConnectionFailed))
        #expect(refused != BelfryDeviceRefused(code: .networkConnectionLost))
        #expect(String(describing: refused).contains("unpaired"))
    }

    @Test func anUnpairedDevicesCallStreamAndDataConnectionAreRefused() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let created = try await server.client(book).create(CreateTerminalRequest())
            server.devices.remove(book.pin)

            let client = server.client(book)
            await #expect(throws: BelfryDeviceRefused.self) { _ = try await client.info() }
            await #expect(throws: BelfryDeviceRefused.self) { _ = try await client.terminals() }
            await #expect(throws: BelfryDeviceRefused.self) {
                _ = try await FrameReader(client.stream(created.id, role: .observer)).next()
            }
            await #expect(throws: BelfryDeviceRefused.self) { _ = try await client.openDataConnection() }
            await #expect(throws: BelfryDeviceRefused.self) { _ = try await client.dataConnection() }
            #expect(client.recordedHandshakes == 0)
        }
    }

    /// The case Batty meets: a client that worked comes back to a server that has since forgotten
    /// its device, on new connections from the same session.
    @Test func aClientThatWorkedIsRefusedOnceItsDeviceIsForgotten() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let serverIdentity = try DeviceIdentity.ephemeral(name: "server")
        let first = try await LoopbackServer.start(pairedClients: [book], serverIdentity: serverIdentity)
        let client = first.client(book)
        do {
            _ = try await client.info()
            let connection = try await client.openDataConnection()
            connection.close()
            try await first.shutdown()
        } catch {
            try? await first.shutdown()
            throw error
        }
        let second = try await LoopbackServer.start(pairedClients: [], serverIdentity: serverIdentity, port: first.port)
        do {
            await #expect(throws: BelfryDeviceRefused.self) { _ = try await client.info() }
            await #expect(throws: BelfryDeviceRefused.self) {
                _ = try await FrameReader(client.stream("t1", role: .observer)).next()
            }
            await #expect(throws: BelfryDeviceRefused.self) { _ = try await client.openDataConnection() }
            #expect(client.recordedHandshakes == 0)
            try await second.shutdown()
        } catch {
            try? await second.shutdown()
            throw error
        }
    }

    @Test func aPairedDeviceLeavesNoHandshakeRecorded() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest())
            _ = try await client.terminals()
            let stream = client.stream(created.id, role: .observer)
            let reader = FrameReader(stream)
            #expect(try await reader.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            let connection = try await client.openDataConnection()
            connection.close()
            stream.close()
            do { while true { _ = try await reader.next() } } catch {}
            #expect(client.recordedHandshakes == 0)
        }
    }

    @Test func theWrongServerKeyStaysAURLError() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let impostor = try DeviceIdentity.ephemeral(name: "impostor").pin
        try await LoopbackServer.with(pairedClients: [book]) { server in
            server.devices.remove(book.pin)
            let client = server.client(book, pin: impostor)
            await #expect(throws: URLError.self) { _ = try await client.info() }
            await #expect(throws: URLError.self) { _ = try await FrameReader(client.stream("t1", role: .observer)).next() }
            await Self.expectNotRefused { _ = try await client.openDataConnection() }
            #expect(client.recordedHandshakes == 0)
        }
    }

    @Test func noClientCertificateStaysAURLError() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let client = server.client(nil)
            await #expect(throws: URLError.self) { _ = try await client.info() }
            await #expect(throws: URLError.self) { _ = try await FrameReader(client.stream("t1", role: .observer)).next() }
            await Self.expectNotRefused { _ = try await client.openDataConnection() }
        }
    }

    @Test func anUnreachableServerStaysAURLError() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let port = try PINPairingEndToEndTests.unusedLoopbackPort()
        let client = BelfryClient(baseURL: URL(string: "https://127.0.0.1:\(port)")!,
                                  serverPin: try DeviceIdentity.ephemeral(name: "server").pin, identity: book.secIdentity)
        await #expect(throws: URLError.self) { _ = try await client.info() }
        await #expect(throws: URLError.self) { _ = try await FrameReader(client.stream("t1", role: .observer)).next() }
        await Self.expectNotRefused { _ = try await client.openDataConnection() }
    }

    /// A data connection that fails before `hello` throws `BelfryDataError.disconnected`, never
    /// the refusal.
    static func expectNotRefused(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected a failure")
        } catch {
            #expect(!(error is BelfryDeviceRefused), "\(error)")
            if case BelfryDataError.disconnected(.failed) = error {} else { Issue.record("unexpected \(error)") }
        }
    }
}
#endif
