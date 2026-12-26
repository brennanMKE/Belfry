// TerminalsServiceTests.swift

import BelfryIdentity
import BelfryProtocol
import BelfryClient
@testable import BelfryServer
@testable import BelfryShell
import Foundation
import Testing

/// Reads snapshots until one passes, so changes that share a snapshot don't matter.
private struct Snapshots {
    let plan: DataChangesPlan
    var ticks: AsyncStream<Void>.AsyncIterator
    var reason = DataReadReason.fresh

    init(_ provider: any PTYProvider, for caller: Caller) async throws {
        let service = try #require(TerminalsDataService(provider: provider))
        plan = try #require(try await service.subscribe(TerminalsService.open, for: caller).changes)
        ticks = await plan.changes().makeAsyncIterator()
    }

    mutating func next(where passes: ([TerminalInfo]) -> Bool = { _ in true }) async throws -> [TerminalInfo] {
        while true {
            if reason != .fresh { try #require(await ticks.next() != nil) }
            let read = try await plan.read(reason)
            reason = .changed
            guard let data = read else { continue }
            let terminals = try BelfryJSON.decoder().decode(TerminalsSnapshot.self, from: data).terminals
            if passes(terminals) { return terminals }
        }
    }
}

/// `terminals/1` (issue 0259).
@Suite(.timeLimit(.minutes(1))) struct TerminalsServiceTests {
    func caller(_ permissions: DevicePermissions, _ name: String = "book") throws -> Caller {
        let pin = try DeviceIdentity.ephemeral(name: name).pin
        return Caller(device: PairedDevice(pin: pin, name: name, pairedAt: Date(), permissions: permissions))
    }

    @Test func activityAloneIsNoChange() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let info = TerminalInfo(id: "t1", title: "sh", createdAt: at, columns: 80, rows: 24)
        var active = info
        active.lastOutputAt = at
        active.lastInputAt = at
        #expect(!TerminalsDataService.differ([info], [active]))
        var titled = active
        titled.title = "vim"
        #expect(TerminalsDataService.differ([info], [titled]) && TerminalsDataService.differ([info], []))
    }

    /// Every change a real provider makes to its list reaches a watcher.
    @Test func aShellProvidersChangesArePushed() async throws {
        let provider = ShellProviderTests().makeProvider()
        let book = try caller(.standard)
        var snapshots = try await Snapshots(provider, for: book)
        #expect(try await snapshots.next().isEmpty)

        let id = try await provider.create(CreateTerminalRequest(command: "cat"), for: book.identity).id
        _ = try await snapshots.next { $0.map(\.id) == [id] }
        let observer = try await provider.attach(id, role: .observer, for: .local("kolo"))
        _ = try await snapshots.next { $0.first?.observerCount == 1 }
        let controller = try await provider.attach(id, role: .controller, for: book.identity)
        _ = try await snapshots.next { $0.first?.controller == "book" }
        await controller.receive(.resize(TerminalGrid(columns: 100, rows: 30)))
        _ = try await snapshots.next { $0.first?.columns == 100 }
        await controller.receive(.input(Data("\u{1B}]0;renamed\u{07}\n".utf8)))
        _ = try await snapshots.next { $0.first?.title == "renamed" }
        await controller.detach()
        _ = try await snapshots.next { $0.first?.controller == nil && $0.first?.lastControlledAt != nil }
        await observer.detach()
        _ = try await snapshots.next { $0.first?.observerCount == 0 }
        try await provider.annotate(id, .attention(TerminalAttention(level: .question, reason: "push?")))
        _ = try await snapshots.next { $0.first?.attention.level == .question }
        try await provider.terminate(id, by: book.identity)
        let ended = try await snapshots.next { $0.first?.state != .running }
        #expect(ended.first?.endedAt != nil)
        try await provider.forget(id, by: book.identity)
        _ = try await snapshots.next { $0.isEmpty }
    }

    @Test func aDeviceIsSentOnlyWhatItMaySee() async throws {
        let provider = EchoProvider()
        let book = try caller([.controlOwn])
        let own = try await provider.create(CreateTerminalRequest(), for: book.identity).id
        let local = try await provider.create(CreateTerminalRequest(), for: .local("dumont")).id
        let other = try await provider.create(CreateTerminalRequest(), for: ClientIdentity(deviceName: "air", keyHash: "aa")).id
        func seen(_ permissions: DevicePermissions) async throws -> [String] {
            var snapshots = try await Snapshots(provider, for: Caller(device: PairedDevice(pin: book.device.pin, name: "book", pairedAt: Date(),
                                                                                permissions: permissions)))
            return try await snapshots.next().map(\.id)
        }
        #expect(try await seen([.controlOwn]) == [own])
        #expect(try await seen([.controlOwn, .observeLocal]) == [own, local])
        #expect(try await seen([.controlOwn, .observeOthers]) == [own, other])
    }

#if os(macOS)
    @Test func aPairedDeviceIsPushedTheListAndReconnectsWhenItMaySeeMore() async throws {
        let clock = ManualDataClock()
        let provider = EchoProvider()
        let service = try #require(TerminalsDataService(provider: provider))
        let hub = DataHub(services: [service], clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], permissions: [.controlOwn], dataHub: hub, provider: provider) { server in
            let client = server.client(book)
            #expect(try await client.info().capabilities?.contains("terminals/1") == true)
            let local = try await provider.create(CreateTerminalRequest(), for: .local("dumont")).id
            let connection = try await client.dataConnection()
            #expect(connection.hello.capabilities == ["terminals/1"])
            func open(_ params: TerminalsListParams, topic: String = TerminalsService.topic) throws -> DataOpen {
                DataOpen(service: DataServiceName.terminals, version: TerminalsService.version, topic: topic, params: try JSONValue(encoding: params))
            }
            for (bad, code) in [(try open(TerminalsListParams(), topic: "watch"), DataErrorCode.unknownRequest),
                                (try open(TerminalsListParams(interval: 0.5)), .badParams),
                                (try open(TerminalsListParams(activityInterval: 5)), .badParams)] {
                do {
                    _ = try await connection.subscribe(bad)
                    Issue.record("not refused")
                } catch BelfryDataError.refused(let error) {
                    #expect(error.code == code)
                }
            }
            let watch = try await connection.subscribe(try open(TerminalsListParams(interval: 5)), as: TerminalsSnapshot.self)
            var updates = watch.makeAsyncIterator()
            let first = try #require(try await updates.next()?.value)
            #expect(first.terminals.isEmpty && abs(first.asOf.timeIntervalSinceNow) < 60)

            let id = try await client.create(CreateTerminalRequest()).id
            #expect(await clock.sleepers() == [.seconds(5)])
            clock.advance(by: .seconds(5))
            // Read after the create's answer, so a snapshot with a lower revision can be dropped.
            let read = try await watch.request(TerminalsService.read, as: TerminalsSnapshot.self)
            #expect(read.terminals.map(\.id) == [id] && read.revision > first.revision)
            let second = try #require(try await updates.next()?.value)
            #expect(second.terminals.map(\.id) == [id] && second.revision > first.revision)
            await #expect(throws: BelfryDataError.self) { try await watch.request(DataRequest(name: "write")) }

            // More to see, though `hello` stays the same: the reconnect gets the wider list.
            try server.server.setPermissions([.controlOwn, .observeLocal], for: book.pin)
            #expect(await connection.ended() == .permissionsChanged(reason: BelfryCloseReason.permissionsChanged))
            let again = try await client.dataConnection()
            let wider = try await again.subscribe(try open(TerminalsListParams()), as: TerminalsSnapshot.self)
            var widerUpdates = wider.makeAsyncIterator()
            let seen = try await widerUpdates.next()?.value.terminals.map(\.id)
            #expect(seen == [id, local].sorted())
            await wider.close()
            again.close()
        }
    }
#endif

    /// Activity alone is sent every `activityInterval`, and a paused subscriber is read for nothing
    /// until it resumes, when the list is read afresh.
    @Test func readsFollowTheIntervalsAndPause() async throws {
        let clock = ManualDataClock()
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let reads = Reads()
        let plan = DataChangesPlan(changes: { ticks }, refreshInterval: .seconds(30)) { await reads.read($0) }
        let producer = SharedProducer(clock: clock, minimumInterval: .seconds(1), sample: { throw DataEnded(reason: .failed) }, changes: plan)
        let (sent, deliver) = AsyncStream<Data>.makeStream()
        var received = sent.makeAsyncIterator()
        let id = UUID()
        #expect(await producer.add(id, interval: .seconds(2), deliver: { deliver.yield($0) }, end: { _ in deliver.finish() }))
        #expect(await received.next() == Data("fresh 1".utf8))
        #expect(await clock.sleepers() == [.seconds(30)])

        tick.yield()
        #expect(await clock.sleepers { $0 == [.seconds(2)] } == [.seconds(2)])
        clock.advance(by: .seconds(2))
        #expect(await received.next() == Data("changed 2".utf8))

        // Nothing to send: the next refresh is a whole interval later, and a change isn't held back.
        await reads.skipNext()
        #expect(await clock.sleepers { $0 == [.seconds(32)] } == [.seconds(32)])
        clock.advance(by: .seconds(30))
        #expect(await clock.sleepers { $0 == [.seconds(62)] } == [.seconds(62)])
        tick.yield()
        #expect(await received.next() == Data("changed 4".utf8))
        clock.advance(by: .seconds(30))
        #expect(await received.next() == Data("refresh 5".utf8))

        await producer.setPaused(id, true)
        tick.yield()
        clock.advance(by: .seconds(300))
        await producer.setPaused(id, false)
        #expect(await received.next() == Data("fresh 6".utf8))
        tick.finish()
        #expect(await received.next() == nil)
    }

    private actor Reads {
        var count = 0
        var skipping = false
        func skipNext() { skipping = true }
        func read(_ reason: DataReadReason) -> Data? {
            count += 1
            defer { skipping = false }
            return skipping ? nil : Data("\(reason) \(count)".utf8)
        }
    }

    @Test func activityIsSentOnlyOnARefresh() async throws {
        let provider = EchoProvider()
        let book = try caller([.controlOwn])
        let service = try #require(TerminalsDataService(provider: provider))
        let open = DataOpen(service: DataServiceName.terminals, version: 1, topic: TerminalsService.topic, params: .object(["activityInterval": .int(30)]))
        let plan = try #require(try await service.subscribe(open, for: book).changes)
        #expect(plan.refreshInterval == .seconds(30))
        #expect(try await service.subscribe(TerminalsService.open, for: book).changes?.refreshInterval == nil)
        let id = try await provider.create(CreateTerminalRequest(), for: book.identity).id
        let controller = try await provider.attach(id, role: .controller, for: book.identity)
        func sends(_ reason: DataReadReason) async throws -> Bool { try await plan.read(reason) != nil }
        #expect(try await sends(.changed))
        #expect(try await !sends(.changed))
        #expect(try await !sends(.refresh))
        await controller.receive(.input(Data("x".utf8)))
        #expect(try await !sends(.changed))
        #expect(try await sends(.refresh))
        #expect(try await sends(.fresh))
    }

#if os(macOS)
    @Test func aProviderThatReportsNoChangesOffersNoService() {
        #expect(TerminalsDataService(provider: ForgetfulProvider(base: EchoProvider())) == nil)
    }
#endif
}
