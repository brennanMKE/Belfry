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
    var iterator: AsyncThrowingStream<Data, any Error>.AsyncIterator

    init(_ provider: any PTYProvider, for caller: Caller) {
        iterator = TerminalsDataService.updates(of: provider, for: caller).makeAsyncIterator()
    }

    mutating func next(where passes: ([TerminalInfo]) -> Bool = { _ in true }) async throws -> [TerminalInfo] {
        while true {
            let data = try #require(try await iterator.next())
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
        var snapshots = Snapshots(provider, for: book)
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
            var snapshots = Snapshots(provider, for: Caller(device: PairedDevice(pin: book.device.pin, name: "book", pairedAt: Date(),
                                                                                permissions: permissions)))
            return try await snapshots.next().map(\.id)
        }
        #expect(try await seen([.controlOwn]) == [own])
        #expect(try await seen([.controlOwn, .observeLocal]) == [own, local])
        #expect(try await seen([.controlOwn, .observeOthers]) == [own, other])
    }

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
                                (try open(TerminalsListParams(interval: 0.5)), .badParams)] {
                do {
                    _ = try await connection.subscribe(bad)
                    Issue.record("not refused")
                } catch BelfryDataError.refused(let error) {
                    #expect(error.code == code)
                }
            }
            let watch = try await connection.subscribe(try open(TerminalsListParams(interval: 5)), as: TerminalsSnapshot.self)
            var updates = watch.makeAsyncIterator()
            #expect(try await updates.next()?.value == TerminalsSnapshot(terminals: []))

            let id = try await client.create(CreateTerminalRequest()).id
            #expect(await clock.sleepers() == [.seconds(5)])
            clock.advance(by: .seconds(5))
            #expect(try await updates.next()?.value.terminals.map(\.id) == [id])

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

    @Test func aProviderThatReportsNoChangesOffersNoService() {
        #expect(TerminalsDataService(provider: ForgetfulProvider(base: EchoProvider())) == nil)
    }
}
