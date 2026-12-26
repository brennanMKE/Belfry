// AttachIfUncontrolledTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import BelfryShell
import Foundation
import Testing

/// Issue 0078: `ifUncontrolled=1` takes control only when nobody else holds it, in one step. The
/// caller's own control counts as free (issue 0082, `ControlledByTests`).
@Suite(.timeLimit(.minutes(1)))
struct AttachIfUncontrolledTests {
    let book = ClientIdentity(deviceName: "book", keyHash: "b00c")
    let air = ClientIdentity(deviceName: "air", keyHash: "a1a1")

    @Test func theWireValuesArePinned() {
        #expect(BelfryCloseCode.controlled == 4002)
        #expect(BelfryCloseReason.controlled == "controlled")
        #expect(BelfryPaths.ifUncontrolled == "ifUncontrolled")
        #expect(BelfryStreamEnd(closeCode: 4002, closeReason: Data("controlled".utf8)) == .controlled(reason: "controlled"))
        #expect(BelfryStreamEnd(closeCode: 1005, closeReason: Data([0x0F, 0xA2]) + Data("controlled".utf8))
            == .controlled(reason: "controlled"))
        #expect(BelfryStreamEnd.controlled(reason: "controlled").shouldReconnect == false)
    }

    /// Issue 0081: the server says it supports the flag, since an older one would take control.
    @Test func theCapabilityIsPinnedAndAdvertisedOnlyWhenTheProviderHasIt() async throws {
        #expect(ServerCapability.streamIfUncontrolled == "stream.ifUncontrolled")
        #expect(DataCapability(ServerCapability.streamIfUncontrolled) == nil)
        let older = ServerInfo(name: "old", serverVersion: "0", keyHash: "")
        #expect(!older.offers(ServerCapability.streamIfUncontrolled))
        var newer = older
        newer.capabilities = [ServerCapability.streamIfUncontrolled, "host/1"]
        #expect(newer.offers(ServerCapability.streamIfUncontrolled))
        #expect(newer.dataCapabilities == [DataCapability(name: "host", major: 1)])

        let both = [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription]
        #expect(BelfryServer.features(of: EchoProvider()) == both + [ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream])
        #expect(BelfryServer.features(of: ShellProviderTests().makeProvider())
            == both + [ServerCapability.terminalNumbers, ServerCapability.terminalsEndedAt, ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.terminalsInputPaste,
                       ServerCapability.streamModes, ServerCapability.streamInputProgress, ServerCapability.streamControl, ServerCapability.streamControllerStream])
        #expect(BelfryServer.features(of: ForgetfulProvider(base: EchoProvider())) == [ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce])
    }

    @Test func theLocalTierAdvertisesItToo() async throws {
        let both = [ServerCapability.streamIfUncontrolled, ServerCapability.streamReplayTruncation, ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription]
        for (provider, expected) in [(EchoProvider() as any PTYProvider, both + [ServerCapability.terminalRelease, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce, ServerCapability.terminalsInput, ServerCapability.streamControllerStream, ServerCapability.localCreateAsParent]),
                                     (ForgetfulProvider(base: EchoProvider()), [ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus, ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce])] {
            let server = try await LocalSocketServer.start(provider: provider)
            let response = try await rawRequest(server.path, .get, BelfryPaths.info)
            #expect(response.code == 200)
            #expect(try BelfryJSON.decoder().decode(ServerInfo.self, from: response.body).capabilities == expected)
            try await server.stop()
        }
    }

    @Test func theQueryFlagIsParsedStrictly() throws {
        #expect(try BelfryServer.ifUncontrolled([:], role: .controller) == false)
        #expect(try BelfryServer.ifUncontrolled(["ifUncontrolled": "0"], role: .controller) == false)
        #expect(try BelfryServer.ifUncontrolled(["ifUncontrolled": "1"], role: .controller) == true)
        #expect(throws: PTYProviderError.invalidRequest("ifUncontrolled needs role=controller")) {
            try BelfryServer.ifUncontrolled(["ifUncontrolled": "1"], role: .observer)
        }
        #expect(throws: PTYProviderError.invalidRequest("ifUncontrolled must be 1 or 0")) {
            try BelfryServer.ifUncontrolled(["ifUncontrolled": "true"], role: .controller)
        }
    }

    @Test func aFreeTerminalIsTaken() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: book)
        let attachment = try await provider.attachIfUncontrolled(created.id, for: book)
        #expect(await attachment.role == .controller)
        #expect(try #require(await provider.info(created.id)).controller == "book")
    }

    @Test func aControlledTerminalIsRefusedAndTheControllerKeepsControl() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: book)
        let controller = try await provider.attach(created.id, role: .controller, for: book)
        await #expect(throws: PTYProviderError.controlled("terminal \(created.id) is controlled by another client")) {
            _ = try await provider.attachIfUncontrolled(created.id, for: air)
        }
        #expect(await controller.role == .controller)
        let info = try #require(await provider.info(created.id))
        #expect(info.controller == "book" && info.observerCount == 0)
        // The controller's next frame is its own echo, not a role change.
        var frames = controller.frames.makeAsyncIterator()
        await controller.receive(.input(Data("x".utf8)))
        #expect(await frames.next() == .output(Data("x".utf8)))
        // Once it detaches, the terminal is free again.
        await controller.detach()
        #expect(try await provider.attachIfUncontrolled(created.id, for: air).role == .controller)
    }

    @Test func concurrentConditionalAttachesHaveExactlyOneWinner() async throws {
        let provider = EchoProvider()
        let created = try await provider.create(CreateTerminalRequest(), for: book)
        let clients = (0..<16).map { ClientIdentity(deviceName: "client \($0)", keyHash: "c\($0)") }
        let results = await withTaskGroup(of: Bool.self) { group in
            for client in clients {
                group.addTask {
                    do {
                        _ = try await provider.attachIfUncontrolled(created.id, for: client)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(results.filter { $0 }.count == 1)
        #expect(try #require(await provider.info(created.id)).observerCount == 0)
    }

    @Test func aProviderWithoutItRefusesRatherThanRacing() async throws {
        let base = EchoProvider()
        let provider = ForgetfulProvider(base: base)
        let created = try await base.create(CreateTerminalRequest(), for: book)
        await #expect(throws: PTYProviderError.conflict("this server can't attach only when uncontrolled")) {
            _ = try await provider.attachIfUncontrolled(created.id, for: book)
        }
        #expect(try #require(await base.info(created.id)).controller == nil)
    }

    @Test func theShellProviderChecksAndTakesInOneStep() async throws {
        let provider = ShellProviderTests().makeProvider()
        let info = try await provider.create(CreateTerminalRequest(command: "cat"), for: book)
        let controller = try await provider.attachIfUncontrolled(info.id, for: book)
        #expect(await controller.role == .controller)
        await #expect(throws: PTYProviderError.controlled("terminal \(info.id) is controlled by another client")) {
            _ = try await provider.attachIfUncontrolled(info.id, for: air)
        }
        #expect(await controller.role == .controller)
        #expect(await provider.terminals().first { $0.id == info.id }?.controller == "book")
        try await provider.terminate(info.id, by: book)
    }

    @Test func theLocalTierPassesTheFlagThrough() async throws {
        let provider = EchoProvider()
        let tier = LocalTier(provider: provider)
        let created = try await provider.create(CreateTerminalRequest(), for: .local("batty"))
        let first = try await tier.attach(created.id, role: .controller, ifUncontrolled: true, for: .local("batty"), secret: nil)
        #expect(await first.role == .controller)
        await #expect(throws: PTYProviderError.controlled("terminal \(created.id) is controlled by another client")) {
            _ = try await tier.attach(created.id, role: .controller, ifUncontrolled: true, for: .local("kolo"), secret: nil)
        }
        await #expect(throws: PTYProviderError.invalidRequest("ifUncontrolled needs role=controller")) {
            _ = try await tier.attach(created.id, role: .observer, ifUncontrolled: true, for: .local("kolo"), secret: nil)
        }
        #expect(await first.role == .controller)
    }

    /// A device and a local client, since a device controls only what it created and its own
    /// control is no longer a refusal.
    @Test func overTheWire() async throws {
        let bookIdentity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [bookIdentity]) { server in
            let bookClient = server.client(bookIdentity)
            let otherClient = server.client(bookIdentity)
            let created = try await bookClient.create(CreateTerminalRequest())

            // Free: attaches as controller, as role=controller would.
            let mine = bookClient.stream(created.id, role: .controller, ifUncontrolled: true)
            let mineFrames = FrameReader(mine)
            #expect(try await mineFrames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await mineFrames.next() == .replayEnd)
            _ = try await mineFrames.next()

            // Another client takes control.
            let local = try await server.provider.attach(created.id, role: .controller, for: .local("batty"))
            #expect(try await mineFrames.next() == .role(.observer))
            var localFrames = local.frames.makeAsyncIterator()
            await local.receive(.input(Data("still batty".utf8)))
            #expect(await localFrames.next() == .output(Data("still batty".utf8)))

            // Controlled: an error frame, then 4002; the controller is untouched.
            let refused = FrameReader(otherClient.stream(created.id, role: .controller, ifUncontrolled: true))
            #expect(try await refused.next() == .error("terminal \(created.id) is controlled by another client"))
            await #expect(throws: BelfryStreamEnd.controlled(reason: BelfryCloseReason.controlled)) { _ = try await refused.next() }
            #expect(await local.role == .controller)
            #expect(try await bookClient.terminals().first?.controller == "batty")

            // The fallback: an observer attach works.
            let watching = FrameReader(otherClient.stream(created.id, role: .observer))
            #expect(try await watching.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await watching.next() == .replay(Data("still batty".utf8)))

            // The flag on an observer is refused by policy.
            let wrong = FrameReader(otherClient.stream(created.id, role: .observer, ifUncontrolled: true))
            #expect(try await wrong.next() == .error("ifUncontrolled needs role=controller"))
            await #expect(throws: BelfryStreamEnd.policy(reason: "ifUncontrolled needs role=controller")) { _ = try await wrong.next() }

            // role=controller without the flag still takes control.
            let taker = FrameReader(otherClient.stream(created.id, role: .controller))
            #expect(try await taker.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await taker.next() == .replay(Data("still batty".utf8)))
            #expect(await localFrames.next() == .role(.observer))
        }
    }

    @Test func concurrentConditionalAttachesOverTheWireHaveExactlyOneWinner() async throws {
        let bookIdentity = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [bookIdentity]) { server in
            let client = server.client(bookIdentity)
            let created = try await client.create(CreateTerminalRequest())
            let stream = client.stream(created.id, role: .controller, ifUncontrolled: true)
            let provider = server.provider
            async let first = FrameReader(stream).next()
            async let localWon = { () async -> Bool in
                do {
                    _ = try await provider.attachIfUncontrolled(created.id, for: .local("batty"))
                    return true
                } catch {
                    return false
                }
            }()
            let (frame, local) = try await (first, localWon)
            if local {
                #expect(frame == .error("terminal \(created.id) is controlled by another client"))
            } else {
                #expect(frame == .replayEnd)
            }
            stream.close()
            withExtendedLifetime(client) {}
        }
    }
}
#endif
