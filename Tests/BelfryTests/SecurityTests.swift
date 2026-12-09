// SecurityTests.swift

import BelfryProtocol
@testable import BelfryServer
@testable import BelfryShell
@testable import BelfryWeb
import Foundation
import Testing

@Suite struct FrameOutletTests {
    func drain(_ outlet: FrameOutlet) async -> [StreamFrame] {
        var frames: [StreamFrame] = []
        for await frame in outlet.frames { frames.append(frame) }
        return frames
    }

    @Test func cutsOffAClientThatQueuesTooManyFrames() async {
        let outlet = FrameOutlet(limits: .init(maxBytes: 1 << 20, maxFrames: 3))
        #expect(outlet.yield(.output(Data("a".utf8))) == .enqueued)
        #expect(outlet.yield(.output(Data("b".utf8))) == .enqueued)
        #expect(outlet.yield(.output(Data("c".utf8))) == .overflowed)
        #expect(outlet.yield(.output(Data("d".utf8))) == .finished)
        #expect(await drain(outlet) == [.output(Data("a".utf8)), .output(Data("b".utf8)), .output(Data("c".utf8)),
                                        .error(FrameOutlet.overflowMessage)])
    }

    @Test func cutsOffAClientThatQueuesTooManyBytes() async {
        let outlet = FrameOutlet(limits: .init(maxBytes: 10, maxFrames: 100))
        #expect(outlet.yield(.output(Data(count: 6))) == .enqueued)
        #expect(outlet.yield(.output(Data(count: 6))) == .overflowed)
        #expect(await drain(outlet).last == .error(FrameOutlet.overflowMessage))
    }

    @Test func aClientThatKeepsUpIsNeverCutOff() async {
        let outlet = FrameOutlet(limits: .init(maxBytes: 10, maxFrames: 2))
        var iterator = outlet.frames.makeAsyncIterator()
        for index in 0..<100 {
            #expect(outlet.yield(.output(Data(count: 6))) == .enqueued, "frame \(index)")
            #expect(await iterator.next() == .output(Data(count: 6)))
        }
        outlet.finish()
        #expect(await iterator.next() == nil)
    }
}

@Suite struct StreamInputTests {
    @Test func refusesGridsOutOfRange() {
        for grid in [TerminalGrid(columns: 0, rows: 24), TerminalGrid(columns: 80, rows: 0),
                     TerminalGrid(columns: StreamGate.maxGridCells + 1, rows: 24), TerminalGrid(columns: 80, rows: .max)] {
            #expect(StreamGate.check(.resize(grid), role: .controller) == .refuse(.error("grid out of range")))
        }
        #expect(StreamGate.check(.resize(TerminalGrid(columns: 300, rows: 100)), role: .controller) == .forward)
    }

    @Test func closeReasonsFitInAControlFrame() {
        let reason = BelfryServer.closeReason(String(repeating: "é", count: 200))
        #expect(reason.utf8.count <= 123)
        #expect(reason.count == 61)
        #expect(BelfryServer.closeReason("short") == "short")
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ShellLimitTests {
    let client = ClientIdentity(deviceName: "test")

    func makeProvider(outputLimits: FrameOutlet.Limits = .init(), maxTerminals: Int = 64) -> ShellProvider {
        ShellProvider(configuration: .init(shell: "/bin/sh", loginShell: false,
                                           environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                                           homeDirectory: NSTemporaryDirectory(), terminateGrace: .milliseconds(200),
                                           outputLimits: outputLimits, maxTerminals: maxTerminals))
    }

    @Test func dropsAnAttachmentThatFallsBehind() async throws {
        let provider = makeProvider(outputLimits: .init(maxBytes: 8, maxFrames: 64))
        let info = try await provider.create(CreateTerminalRequest(command: "yes overflowing"), for: client)
        let attachment = try await provider.attach(info.id, role: .observer, for: client)
        var last: StreamFrame?
        for await frame in attachment.frames { last = frame }
        #expect(last == .error(FrameOutlet.overflowMessage))
        #expect(await provider.terminals().first?.observerCount == 0)
        let again = try await provider.attach(info.id, role: .controller, for: client)
        #expect(!again.replay.isEmpty)
        try await provider.terminate(info.id, by: client)
    }

    @Test func capsRunningTerminals() async throws {
        let provider = makeProvider(maxTerminals: 1)
        let first = try await provider.create(CreateTerminalRequest(command: "cat"), for: client)
        await #expect(throws: PTYProviderError.conflict("too many terminals (1); end one first")) {
            _ = try await provider.create(CreateTerminalRequest(command: "cat"), for: client)
        }
        let attachment = try await provider.attach(first.id, role: .observer, for: client)
        try await provider.terminate(first.id, by: client)
        for await _ in attachment.frames {}
        let second = try await provider.create(CreateTerminalRequest(command: "cat"), for: client)
        try await provider.terminate(second.id, by: client)
    }
}

@Suite struct WebSessionTests {
    let rp = WebAuthnRelyingParty(id: "mini.example.ts.net", origin: "https://mini.example.ts.net:8446")

    func signedIn() async throws -> (WebAuthenticator, FakeAuthenticator, String) {
        let auth = try WebAuthenticator(configuration: .init(ownerLogin: nil, relyingParty: rp, serverName: "mini", credentialsFile: nil))
        let fake = FakeAuthenticator(rpID: rp.id, origin: rp.origin)
        let options = try await auth.beginRegistration(cookieHeader: nil, setupCode: await auth.currentSetupCode)
        let token = try await auth.finishRegistration(fake.registration(options))
        return (auth, fake, "\(WebAuthenticator.cookieName)=\(token)")
    }

    @Test func pendingChallengesAreCapped() async throws {
        let (auth, fake, _) = try await signedIn()
        let first = await auth.beginSignIn()
        for _ in 0..<WebAuthenticator.maxPendingChallenges { _ = await auth.beginSignIn() }
        await #expect(throws: WebAuthenticator.Failure.unknownChallenge) {
            _ = try await auth.finishSignIn(fake.assertion(first))
        }
        let latest = await auth.beginSignIn()
        _ = try await auth.finishSignIn(fake.assertion(latest))
    }

    @Test func aCredentialRegistersOnce() async throws {
        let (auth, fake, cookie) = try await signedIn()
        let options = try await auth.beginRegistration(cookieHeader: cookie, setupCode: nil)
        await #expect(throws: WebAuthenticator.Failure.verification("credential already registered")) {
            _ = try await auth.finishRegistration(fake.registration(options))
        }
        #expect(await auth.status(cookieHeader: nil).passkeyCount == 1)
    }

    @Test func waitingEndsWithTheSession() async throws {
        let (auth, _, cookie) = try await signedIn()
        await auth.waitUntilSessionEnds(cookieHeader: "\(WebAuthenticator.cookieName)=forged")
        await auth.waitUntilSessionEnds(cookieHeader: nil)
        let waiter = Task { await auth.waitUntilSessionEnds(cookieHeader: cookie) }
        await auth.signOut(cookieHeader: cookie)
        await waiter.value
        #expect(await auth.isSignedIn(cookieHeader: cookie) == false)
    }

    @Test func cancellingAWaitReturns() async throws {
        let (auth, _, cookie) = try await signedIn()
        let waiter = Task { await auth.waitUntilSessionEnds(cookieHeader: cookie) }
        waiter.cancel()
        await waiter.value
        #expect(await auth.isSignedIn(cookieHeader: cookie))
    }
}
