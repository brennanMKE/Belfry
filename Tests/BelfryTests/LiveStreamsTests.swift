// LiveStreamsTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// Issue 0123: a drop that lands while a stream opens still closes it.
@Suite(.timeLimit(.minutes(1))) struct LiveStreamsTests {
    static let book = KeyPin(hex: String(repeating: "b", count: 64))
    static let air = KeyPin(hex: String(repeating: "a", count: 64))

    func admitted(_ admission: LiveStreams.Admission) -> Bool {
        if case .registered = admission { true } else { false }
    }

    func dropped(_ admission: LiveStreams.Admission) -> LiveStreams.Drop? {
        if case .dropped(let drop) = admission { drop } else { nil }
    }

    @Test func aDropAfterTheTicketRefusesTheRegistration() {
        let streams = LiveStreams()
        let ticket = streams.ticket(Self.book, kind: .terminal)
        streams.drop(Self.book, .unpaired)
        #expect(dropped(streams.register(ticket) { _ in }) == .unpaired)
        #expect(streams.count == 0)
        #expect(admitted(streams.register(streams.ticket(Self.book, kind: .terminal)) { _ in }))
    }

    @Test func theLatestMissedDropIsTheOneReported() {
        let streams = LiveStreams()
        let ticket = streams.ticket(Self.book, kind: .terminal)
        streams.drop(Self.book, .permissionsChanged)
        streams.dropAll(reason: BelfryCloseReason.ownerRemoved)
        #expect(dropped(streams.register(ticket) { _ in })
            == LiveStreams.Drop(code: BelfryCloseCode.policy, reason: BelfryCloseReason.ownerRemoved))
    }

    @Test func dropsOfAnotherDeviceOrKindDontCount() {
        let streams = LiveStreams()
        let terminal = streams.ticket(Self.book, kind: .terminal)
        let data = streams.ticket(Self.book, kind: .data)
        streams.drop(Self.air, .unpaired)
        streams.drop(Self.book, .permissionsChanged, kinds: [.data])
        #expect(admitted(streams.register(terminal) { _ in }))
        #expect(dropped(streams.register(data) { _ in }) == .permissionsChanged)
    }

    @Test func aStreamOfUnknownDeviceIsRefusedAfterAnyDrop() {
        let streams = LiveStreams()
        let unknown = streams.ticket(nil, kind: .terminal)
        streams.drop(Self.air, .unpaired)
        #expect(dropped(streams.register(unknown) { _ in }) == .unpaired)
    }

    @Test func dropAllAfterTheTicketRefuses() {
        let streams = LiveStreams()
        let ticket = streams.ticket(Self.book, kind: .data)
        streams.dropAll(reason: BelfryCloseReason.ownerChanged)
        #expect(dropped(streams.register(ticket) { _ in })?.reason == BelfryCloseReason.ownerChanged)
    }
}

#if os(macOS)
import BelfryClient

@Suite(.timeLimit(.minutes(1))) struct StreamOpeningDropTests {
    /// A device store that unpairs `pin` (through `onLookup`) right after the first lookup
    /// answers: the moment between the caller's check and its registration.
    final class UnpairingStore: PairedDeviceStore {
        let inner: InMemoryPairedDeviceStore
        let onLookup = Mutex<(@Sendable () -> Void)?>(nil)

        init(_ inner: InMemoryPairedDeviceStore) { self.inner = inner }

        func device(for pin: KeyPin) -> PairedDevice? {
            let device = inner.device(for: pin)
            if let hook = onLookup.withLock({ hook in defer { hook = nil }; return hook }) { hook() }
            return device
        }

        func all() -> [PairedDevice] { inner.all() }
        func save(_ device: PairedDevice) throws { try inner.save(device) }
        func remove(_ pin: KeyPin) throws { try inner.remove(pin) }
    }

    @Test func aDataConnectionWhoseDeviceIsUnpairedAfterItsCheckIsClosed() async throws {
        let fixture = DataFixture()
        let store = UnpairingStore(fixture.devices)
        let streams = LiveStreams()
        store.onLookup.withLock { $0 = { try? store.inner.remove(DataFixture.book); streams.drop(DataFixture.book, .unpaired) } }
        let transport = PipeTransport()
        let serving = Task {
            await fixture.hub.serve(transport: transport, inbound: transport.inbound, pin: DataFixture.book, devices: store,
                                    liveStreams: streams)
        }
        #expect(Int(await transport.closed()) == BelfryCloseCode.policy)
        await serving.value
        #expect(streams.count == 0)
        var sent = transport.sent.makeAsyncIterator()
        #expect(await sent.next() == nil)
    }

    @Test func aDeviceUnpairedWhileItsStreamAttachesLosesTheStream() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let provider = EchoProvider()
        try await LoopbackServer.with(pairedClients: [book], provider: provider) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest(command: "echo"))
            let unpaired = Mutex(0)
            await provider.runBeforeNextAttach { unpaired.withLock { $0 = (try? server.server.unpair(book.pin)) ?? -1 } }
            let frames = FrameReader(client.stream(created.id, role: .controller))
            await #expect(throws: BelfryStreamEnd.policy(reason: BelfryCloseReason.deviceUnpaired)) {
                while true { _ = try await frames.next() }
            }
            #expect(unpaired.withLock { $0 } == 1)
            #expect(server.server.liveStreams.count == 0)
        }
    }
}
#endif
