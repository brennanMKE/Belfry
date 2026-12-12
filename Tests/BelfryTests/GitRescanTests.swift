// GitRescanTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
import BelfryShell
@testable import BelfryServer
@testable import BelfrySystem
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct GitRescanTests {
    let hubClock = ManualDataClock()
    let scanClock = ManualDataClock()
    let watchers = ManualWatchers()

    @Test func theRequestAndCapabilityArePinned() throws {
        #expect(GitService.Request.rescan == "rescan")
        #expect(ServerCapability.gitRescan == "git.rescan")
        let fixture = try GitFixture()
        let service = GitDataService(runner: ProcessCommandRunner(), home: fixture.root, clock: scanClock,
                                     watchers: watchers.factory)
        #expect(DataHub(services: [service]).capabilities == ["git/1", ServerCapability.gitRescan])
        #expect(!DataHub(services: [HostDataService(reader: FakeHostReader([]))]).capabilities.contains(ServerCapability.gitRescan))
    }

    @Test func aRescanKeepsTheSpacingAndTheSlotsAndSaysItWasAsked() async throws {
        let clock = ManualDataClock()
        let gate = ScanGate(limit: 1)
        let (events, sink) = AsyncStream<String>.makeStream()
        let schedule = ScanSchedule(clock: clock, gate: gate, debounce: .milliseconds(400), minimumSpacing: .seconds(1))
        let scheduler = ScanScheduler(schedule: schedule) { asked in sink.yield("\(clock.now) \(asked)") }
        var log = events.makeAsyncIterator()
        await scheduler.start()
        #expect(await log.next() == "\(Duration.zero) false")

        // Asked at once, it still waits out the 1 s spacing since the last start.
        await scheduler.rescan()
        #expect(await clock.sleepers() == [.seconds(1)])

        // And it waits for a free slot.
        #expect(await gate.acquire())
        clock.advance(by: .seconds(1))
        while gate.waiting < 1 { await Task.yield() }
        gate.release()
        #expect(await log.next() == "\(Duration.seconds(1)) true")

        // A change after it is not a rescan.
        await scheduler.changed()
        #expect(await clock.sleepers(where: { $0 == [.seconds(2)] }) == [.seconds(2)])
        clock.advance(by: .seconds(1))
        #expect(await log.next() == "\(Duration.seconds(2)) false")
        await scheduler.stop()
    }

    /// git missing at first, then a rescan finds the repository; a second rescan resends the
    /// unchanged snapshot, so the client sees its answer.
    @Test func aRescanRecoversAFailedLookupAndResendsAnUnchangedSnapshot() async throws {
        let fixture = try GitFixture()
        try fixture.makeRepository()
        let toplevel = fixture.real + "/repo"
        let available = Atomic<Bool>(false)
        let service = GitDataService(runner: ProcessCommandRunner(), home: fixture.root, clock: scanClock,
                                     watchers: watchers.factory,
                                     git: { available.load(ordering: .relaxed) ? GitExecutable.locate() : nil }, now: { Date() })
        let hub = DataHub(services: [service], clock: hubClock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], dataHub: hub) { server in
            let client = server.client(book)
            #expect(try await client.info().offers(ServerCapability.gitRescan))
            let connection = try await client.dataConnection()
            #expect(connection.hello.capabilities == ["git/1"])
            let subscription = try await connection.subscribe(service: DataServiceName.git, version: GitService.version,
                                                              topic: GitService.statusTopic,
                                                              params: GitStatusParams(path: "~/repo"), as: GitStatusUpdate.self)
            var updates = subscription.makeAsyncIterator()
            func next() async throws -> GitStatusUpdate {
                _ = await hubClock.sleepers()
                hubClock.advance(by: .seconds(1))
                return try #require(try await updates.next()).value
            }
            var update = try #require(try await updates.next()).value
            while update.state == .loading { update = try await next() }
            #expect(update == .scanFailed(.gitUnavailable, "git isn't installed on the server"))
            #expect(service.scansStarted == 1)

            // Nothing changed on disk, so only the rescan looks again, once the spacing allows.
            available.store(true, ordering: .relaxed)
            #expect(try await subscription.request(DataRequest(name: GitService.Request.rescan)) == .object([:]))
            #expect(await scanClock.sleepers() == [.seconds(1)])
            #expect(service.scansStarted == 1)
            scanClock.advance(by: .seconds(1))
            let found = try await next()
            #expect(found.state == .snapshot && found.status?.toplevel == toplevel)
            await watchers.waitForWatcher([toplevel])
            let scans = service.scansStarted

            // A rescan of an unchanged repository still sends its result.
            #expect(try await subscription.request(DataRequest(name: GitService.Request.rescan)) == .object([:]))
            let due = try #require(await scanClock.sleepers().max())
            #expect(due > scanClock.now)
            scanClock.advance(by: due - scanClock.now)
            let again = try await next()
            #expect(again.state == .snapshot && again.status?.toplevel == toplevel && again.status?.branch == "main")
            #expect(service.scansStarted == scans + 1)

            do {
                _ = try await subscription.request(DataRequest(name: "refresh"))
                Issue.record("an unknown request was answered")
            } catch let BelfryDataError.requestFailed(error) {
                #expect(error.code == .unknownRequest)
            }
            await subscription.close()
            await service.stop()
            connection.close()
        }
    }
}
#endif
