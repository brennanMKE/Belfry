// ControlOthersTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Synchronization
import Testing

/// Issue 0016: `controlOthers`, off by default.
@Suite struct ControlOthersTests {
    let me = KeyPin(hex: String(repeating: "a", count: 64))
    let other = KeyPin(hex: String(repeating: "b", count: 64))

    func caller(_ permissions: DevicePermissions) -> Caller {
        Caller(device: PairedDevice(pin: me, name: "me", pairedAt: Date(), permissions: permissions))
    }

    func terminal(_ creator: TerminalCreator?, policy: ControllerPolicy = .any) -> TerminalInfo {
        TerminalInfo(id: "t", title: "t", createdAt: Date(), columns: 80, rows: 24, creator: creator, controllerPolicy: policy)
    }

    var theirs: TerminalInfo { terminal(.device(name: "x", keyHash: other.hex)) }
    var local: TerminalInfo { terminal(.local(client: "batty")) }
    var unrecorded: TerminalInfo { terminal(nil) }

    func outcomes(_ caller: Caller, _ terminal: TerminalInfo) -> [String] {
        ([.observe, .control, .terminate, .forget] as [Caller.Action]).map { action -> String in
            do throws(PTYProviderError) {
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
    }

    @Test func isOffForNewDevicesAndNeverGrantedByMigration() throws {
        #expect(!DevicePermissions.standard.contains(.controlOthers))
        #expect(!DevicePermissions.defaultOn.contains(.controlOthers))
        #expect(!PairedDevice(pin: me, name: "me", pairedAt: Date()).permissions.contains(.controlOthers))
        #expect(DevicePermissions.controlOthers.rawValue == 1 << 5)
        #expect(DevicePermissions.controlOthers.names == ["controlOthers"])
        #expect(DevicePermissions(names: ["controlOwn", "controlOthers"]) == [.controlOwn, .controlOthers])

        let json = """
        [{"name": "book", "pairedAt": "2026-12-01T10:00:00Z", "permissions": 1, "pin": {"hex": "\(me.hex)"}},
         {"name": "air", "pairedAt": "2026-12-01T11:00:00Z", "permissions": 3, "defaultsApplied": 16, "pin": {"hex": "\(other.hex)"}}]
        """
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-controlothers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "paired-devices.json")
        try Data(json.utf8).write(to: url)
        let store = try FilePairedDeviceStore(url: url)
        try store.applyDefaultPermissions()
        #expect(store.device(for: me)?.permissions == [.controlOwn, .logs])
        #expect(store.device(for: other)?.permissions == [.controlOwn, .observeOthers])
        #expect(try FilePairedDeviceStore(url: url).device(for: me)?.permissions.contains(.controlOthers) == false)
    }

    @Test func withoutItOthersAndLocalTerminalsAreObserveOnlyAsBefore() {
        let standard = caller(DevicePermissions.standard.union(.observeLocal))
        #expect(outcomes(standard, theirs) == ["ok", "refused", "refused", "refused"])
        #expect(outcomes(standard, local) == ["ok", "refused", "refused", "refused"])
        #expect(outcomes(caller(.standard), local) == ["hidden", "hidden", "hidden", "hidden"])
        // Without controlOwn it grants nothing.
        let alone = caller([.observeOthers, .controlOthers])
        #expect(outcomes(alone, theirs) == ["ok", "refused", "refused", "refused"])
        #expect(outcomes(alone, local) == ["hidden", "hidden", "hidden", "hidden"])
        #expect(!alone.controlsOthers)
    }

    @Test func withControlOwnItControlsAndSeesEveryCreatorsTerminals() {
        let both = caller([.controlOwn, .controlOthers])
        #expect(both.controlsOthers)
        for terminal in [theirs, local, unrecorded, terminal(.unknown(type: "future"))] {
            #expect(both.canSee(terminal))
            #expect(outcomes(both, terminal) == ["ok", "ok", "ok", "ok"])
            #expect(both.mayHold(.controller, on: terminal) && both.mayHold(.observer, on: terminal))
        }
        #expect(both.canSee(creator: nil) && both.canSee(creator: .local(client: "batty")))
    }

    @Test func anotherCreatorsCreatorOnlyProcessStaysTheirs() {
        let both = caller([.controlOwn, .controlOthers])
        let agent = terminal(.device(name: "x", keyHash: other.hex), policy: .creatorOnly)
        let localAgent = terminal(.local(client: "kolo"), policy: .creatorOnly)
        #expect(outcomes(both, agent) == ["ok", "refused", "refused", "ok"])
        #expect(outcomes(both, localAgent) == ["ok", "refused", "refused", "ok"])
        #expect(throws: PTYProviderError.notPermitted("only the creator of this process may control it")) {
            try both.check(.control, on: agent)
        }
        #expect(!both.mayHold(.controller, on: agent) && both.mayHold(.observer, on: agent))
        let mine = terminal(.device(name: "me", keyHash: me.hex), policy: .creatorOnly)
        #expect(outcomes(both, mine) == ["ok", "ok", "ok", "ok"])
    }

    @Test func aNarrowDropKeepsTheStreamsTheNewPermissionsAllow() {
        let streams = LiveStreams()
        let after = caller(.standard)
        let closed = Mutex<[String]>([])
        func open(_ name: String, _ terminal: TerminalInfo?, _ role: TerminalRole) {
            var ticket = streams.ticket(me, kind: .terminal)
            ticket.target = terminal.map { LiveStreams.Target(terminal: $0, role: role) }
            _ = streams.register(ticket) { _ in closed.withLock { $0.append(name) } }
        }
        open("own controller", terminal(.device(name: "me", keyHash: me.hex)), .controller)
        open("their controller", theirs, .controller)
        open("their observer", theirs, .observer)
        open("local observer", local, .observer)
        open("untargeted", nil, .observer)
        let missed = { () -> LiveStreams.Ticket in
            var ticket = streams.ticket(me, kind: .terminal)
            ticket.target = LiveStreams.Target(terminal: theirs, role: .controller)
            return ticket
        }()
        var kept = streams.ticket(me, kind: .terminal)
        kept.target = LiveStreams.Target(terminal: theirs, role: .observer)

        #expect(streams.drop(me, .permissionsChanged, kinds: [.terminal]) { after.mayHold($0.role, on: $0.terminal) } == 3)
        #expect(Set(closed.withLock { $0 }) == ["their controller", "local observer", "untargeted"])
        #expect(streams.count == 2)
        if case .dropped(let drop) = streams.register(missed, drop: { _ in }) {
            #expect(drop == .permissionsChanged)
        } else {
            Issue.record("a controller stream checked before the drop was admitted")
        }
        if case .dropped = streams.register(kept, drop: { _ in }) {
            Issue.record("an observer stream the new permissions allow was dropped")
        }
        let unknown = streams.ticket(nil, kind: .terminal)
        streams.drop(me, .permissionsChanged, kinds: [.terminal]) { _ in true }
        if case .registered = streams.register(unknown, drop: { _ in }) {
            Issue.record("a stream of unknown device survived a drop")
        }
    }
}

#if os(macOS)
@testable import BelfryClient

@Suite(.timeLimit(.minutes(1))) struct ControlOthersEndToEndTests {
    /// Reads until a frame `matches`, at most `limit` frames.
    func frame(_ reader: FrameReader, limit: Int = 20, _ matches: (StreamFrame) -> Bool) async throws -> StreamFrame {
        for _ in 0..<limit {
            let frame = try await reader.next()
            if matches(frame) { return frame }
        }
        throw LoopbackError.streamEnded
    }

    func opened(_ stream: BelfryStream) async throws -> FrameReader {
        let reader = FrameReader(stream)
        _ = try await frame(reader) { $0 == .replayEnd }
        return reader
    }

    func refusal(_ stream: BelfryStream) async throws -> String? {
        let frames = FrameReader(stream)
        guard case .error(let message) = try await frames.next() else { return nil }
        return message
    }

    @Test func overMutualTLSItControlsOthersAndLocalTerminalsUntilRevoked() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        let air = try DeviceIdentity.ephemeral(name: "air")
        try await LoopbackServer.with(pairedClients: [book, air]) { server in
            let bookClient = server.client(book)
            let airClient = server.client(air)
            let shell = try await bookClient.create(CreateTerminalRequest(command: "echo"))
            let agent = try await bookClient.create(CreateTerminalRequest(command: "echo", controllerPolicy: .creatorOnly))
            let local = try await server.provider.create(CreateTerminalRequest(command: "local"), for: .local("batty"))
            let notTheirs = "not permitted: only the device that created this terminal may do that"

            // Standard: observe only, and the local terminal is hidden.
            #expect(try await airClient.device().permissions == ["controlOwn", "observeOthers", "logs"])
            #expect(try await refusal(airClient.stream(shell.id, role: .controller)) == notTheirs)
            await #expect(throws: BelfryClientError.http(status: 409, message: notTheirs, code: BelfryErrorCode.notPermitted)) {
                try await airClient.terminate(shell.id)
            }
            #expect(try await refusal(airClient.stream(local.id, role: .controller)) == "no terminal \(local.id)")

            try server.server.setPermissions(DevicePermissions.standard.union(.controlOthers), for: air.pin)
            #expect(try await airClient.device().permissions == ["controlOwn", "observeOthers", "logs", "controlOthers"])
            #expect(Set(try await airClient.terminals().map(\.id)) == [shell.id, agent.id, local.id])

            // Takes control from book, types and resizes; book sees both.
            let bookStream = bookClient.stream(shell.id, role: .controller)
            let bookFrames = try await opened(bookStream)
            let airStream = airClient.stream(shell.id, role: .controller)
            let airFrames = try await opened(airStream)
            #expect(try await frame(bookFrames) { $0 == .role(.observer) } == .role(.observer))
            try await airStream.send(.input(Data("from air".utf8)))
            #expect(try await frame(bookFrames) { if case .output = $0 { true } else { false } } == .output(Data("from air".utf8)))
            let grid = TerminalGrid(columns: 120, rows: 40)
            try await airStream.send(.resize(grid))
            #expect(try await frame(bookFrames) { $0 == .geometry(grid) } == .geometry(grid))
            #expect(await server.provider.info(shell.id)?.controlledBy == .device(name: "client 2", keyHash: air.pin.hex))
            #expect(try await airClient.updateTags(shell.id, add: ["from-air"]) == ["from-air"])
            #expect(try await airClient.updateDescription(shell.id, to: "shared") == "shared")

            // A local terminal nobody controls, with ifUncontrolled; then ended.
            let localStream = airClient.stream(local.id, role: .controller, ifUncontrolled: true)
            _ = try await opened(localStream)
            #expect(await server.provider.info(local.id)?.controlledBy == .device(name: "client 2", keyHash: air.pin.hex))
            try await airClient.terminate(local.id)
            #expect(try await airClient.terminals().first { $0.id == local.id }?.state != .running)

            // The agent stays book's.
            let creatorOnly = "not permitted: only the creator of this process may control it"
            #expect(try await refusal(airClient.stream(agent.id, role: .controller)) == creatorOnly)
            await #expect(throws: BelfryClientError.http(status: 409, message: creatorOnly, code: BelfryErrorCode.notPermitted)) {
                try await airClient.terminate(agent.id)
            }
            await #expect(throws: BelfryClientError.http(status: 409, message: creatorOnly, code: BelfryErrorCode.notPermitted)) {
                _ = try await airClient.updateTags(agent.id, add: ["x"])
            }

            // Revoking closes only the streams it may no longer hold.
            let own = try await airClient.create(CreateTerminalRequest(command: "echo"))
            let ownStream = airClient.stream(own.id, role: .controller)
            let ownFrames = try await opened(ownStream)
            let watching = try await opened(airClient.stream(agent.id, role: .observer))
            try server.server.setPermissions(.standard, for: air.pin)
            await #expect(throws: BelfryStreamEnd.permissionsChanged(reason: BelfryCloseReason.permissionsChanged)) {
                while true { _ = try await airFrames.next() }
            }
            try await ownStream.send(.input(Data("still mine".utf8)))
            #expect(try await frame(ownFrames) { if case .output = $0 { true } else { false } } == .output(Data("still mine".utf8)))
            let agentStream = bookClient.stream(agent.id, role: .controller)
            _ = try await opened(agentStream)
            try await agentStream.send(.input(Data("agent".utf8)))
            #expect(try await frame(watching) { if case .output = $0 { true } else { false } } == .output(Data("agent".utf8)))
            #expect(try await refusal(airClient.stream(shell.id, role: .controller)) == notTheirs)
            await #expect(throws: BelfryClientError.http(status: 409, message: notTheirs, code: BelfryErrorCode.notPermitted)) {
                try await airClient.terminate(shell.id)
            }
        }
    }
}
#endif
