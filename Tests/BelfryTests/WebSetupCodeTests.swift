// WebSetupCodeTests.swift

import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
@testable import BelfryWeb
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Testing

@Suite struct WebSetupCodeStateTests {
    let rp = WebAuthnRelyingParty(id: "localhost", origin: "http://localhost:7631")

    func authenticator(_ variant: BelfryVariant = .prod) throws -> WebAuthenticator {
        try WebAuthenticator(configuration: .init(ownerLogin: nil, relyingParty: rp, serverName: "mini", credentialsFile: nil,
                                                  variant: variant))
    }

    @Test func aPasskeyUsesTheCodeAndANewOneReplacesIt() async throws {
        let auth = try authenticator()
        let first = await auth.setupCodeStatus()
        #expect(first.state == .available && first.passkeys == 0)
        let current = await auth.currentSetupCode
        #expect(first.code == current)

        let fake = FakeAuthenticator(rpID: rp.id, origin: rp.origin)
        let options = try await auth.beginRegistration(cookieHeader: nil, setupCode: first.code)
        _ = try await auth.finishRegistration(fake.registration(options))
        let used = await auth.setupCodeStatus()
        #expect(used == LocalWebSetupCode(state: .used, code: nil, passkeys: 1))

        let renewed = await auth.renewSetupCode()
        #expect(renewed.state == .available && renewed.passkeys == 1)
        #expect(renewed.code != nil && renewed.code != first.code)
        _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: renewed.code)
    }

    @Test func wrongTriesLockTheCodeUntilANewOne() async throws {
        let auth = try authenticator()
        let code = try #require(await auth.currentSetupCode)
        for _ in 0..<WebAuthenticator.maxSetupAttempts {
            await #expect(throws: WebAuthenticator.Failure.badSetupCode) {
                _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: "0000-000x")
            }
        }
        let locked = await auth.setupCodeStatus()
        #expect(locked == LocalWebSetupCode(state: .locked, code: nil, passkeys: 0))
        await #expect(throws: WebAuthenticator.Failure.badSetupCode) {
            _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: code)
        }
        let renewed = try #require(await auth.renewSetupCode().code)
        _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: renewed)
    }

    @Test func aRegistrationStartedWithAnOldCodeIsRefusedAndTheNewCodeStillWorks() async throws {
        let auth = try authenticator()
        let old = await auth.currentSetupCode
        let options = try await auth.beginRegistration(cookieHeader: nil, setupCode: old)
        let renewed = await auth.renewSetupCode()
        await #expect(throws: WebAuthenticator.Failure.self) {
            _ = try await auth.finishRegistration(FakeAuthenticator(rpID: rp.id, origin: rp.origin).registration(options))
        }
        let now = await auth.setupCodeStatus()
        #expect(now == LocalWebSetupCode(state: .available, code: renewed.code, passkeys: 0))

        let fresh = try await auth.beginRegistration(cookieHeader: nil, setupCode: renewed.code)
        _ = try await auth.finishRegistration(FakeAuthenticator(rpID: rp.id, origin: rp.origin).registration(fresh))
        #expect(await auth.setupCodeStatus() == LocalWebSetupCode(state: .used, code: nil, passkeys: 1))
    }

    @Test func oneCodeEnrollsOnlyTheFirstOfTwoOutstandingRegistrations() async throws {
        let auth = try authenticator()
        let code = await auth.currentSetupCode
        let first = try await auth.beginRegistration(cookieHeader: nil, setupCode: code)
        let second = try await auth.beginRegistration(cookieHeader: nil, setupCode: code)
        _ = try await auth.finishRegistration(FakeAuthenticator(rpID: rp.id, origin: rp.origin).registration(first))
        let other = FakeAuthenticator(credentialID: Data(repeating: 7, count: 16), rpID: rp.id, origin: rp.origin)
        await #expect(throws: WebAuthenticator.Failure.self) {
            _ = try await auth.finishRegistration(other.registration(second))
        }
        #expect(await auth.setupCodeStatus().passkeys == 1)
    }

    @Test func lockingTheCodeRefusesItsOutstandingRegistrations() async throws {
        let auth = try authenticator()
        let options = try await auth.beginRegistration(cookieHeader: nil, setupCode: await auth.currentSetupCode)
        for _ in 0..<WebAuthenticator.maxSetupAttempts {
            await #expect(throws: WebAuthenticator.Failure.badSetupCode) {
                _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: "0000-000x")
            }
        }
        #expect(await auth.setupCodeStatus().state == .locked)
        await #expect(throws: WebAuthenticator.Failure.self) {
            _ = try await auth.finishRegistration(FakeAuthenticator(rpID: rp.id, origin: rp.origin).registration(options))
        }
        #expect(await auth.setupCodeStatus().passkeys == 0)
    }

    @Test func signingOutRefusesTheSessionsOutstandingRegistrations() async throws {
        let auth = try authenticator()
        let setup = try await auth.beginRegistration(cookieHeader: nil, setupCode: await auth.currentSetupCode)
        let token = try await auth.finishRegistration(FakeAuthenticator(rpID: rp.id, origin: rp.origin).registration(setup))
        let cookie = "\(auth.sessionCookieName)=\(token)"
        let added = try await auth.beginRegistration(cookieHeader: cookie, setupCode: nil)
        await auth.signOut(cookieHeader: cookie)
        let other = FakeAuthenticator(credentialID: Data(repeating: 7, count: 16), rpID: rp.id, origin: rp.origin)
        await #expect(throws: WebAuthenticator.Failure.self) {
            _ = try await auth.finishRegistration(other.registration(added))
        }
        #expect(await auth.setupCodeStatus().passkeys == 1)
    }

    @Test func aSignedInSessionStillAddsAPasskey() async throws {
        let auth = try authenticator()
        let setup = try await auth.beginRegistration(cookieHeader: nil, setupCode: await auth.currentSetupCode)
        let token = try await auth.finishRegistration(FakeAuthenticator(rpID: rp.id, origin: rp.origin).registration(setup))
        let added = try await auth.beginRegistration(cookieHeader: "\(auth.sessionCookieName)=\(token)", setupCode: nil)
        let other = FakeAuthenticator(credentialID: Data(repeating: 7, count: 16), rpID: rp.id, origin: rp.origin)
        _ = try await auth.finishRegistration(other.registration(added))
        #expect(await auth.setupCodeStatus().passkeys == 2)
    }

    @Test func theCodeTravelsToTheNextImage() async throws {
        let before = try authenticator()
        _ = await #expect(throws: WebAuthenticator.Failure.badSetupCode) {
            _ = try await before.beginRegistration(cookieHeader: nil, setupCode: "1")
        }
        let exported = await before.exportSetupCode()
        let data = try PropertyListEncoder().encode(exported)
        let after = try authenticator()
        await after.importSetupCode(try PropertyListDecoder().decode(WebAuthenticator.SetupCodeHandoff.self, from: data))
        let carried = await after.setupCodeStatus()
        let original = await before.setupCodeStatus()
        #expect(carried == original)
        let failures = await after.exportSetupCode().failures
        #expect(failures == 1)

        let locked = try authenticator()
        await locked.importSetupCode(.init(state: .locked, code: "1234-5678", failures: 5))
        let lockedState = await locked.setupCodeStatus()
        #expect(lockedState.state == .locked && lockedState.code == nil)

        let kept = try authenticator()
        let own = await kept.currentSetupCode
        await kept.importSetupCode(.init(state: .available, code: "garbage", failures: 0))
        let still = await kept.currentSetupCode
        #expect(still == own)
    }

    @Test func thePageAndErrorsNameTheVariantsAppAndCommand() async throws {
        let status = await (try authenticator(.beta)).status(cookieHeader: nil)
        #expect(status.setupCodeApp == "Belfry Beta app › Status")
        #expect(status.setupCodeCommand == "belfry-beta web setup-code")
        #expect(WebAuthenticator.setupCodeHint(.prod).hasPrefix("Belfry app › Status"))
        let response = try Web.authFailure(WebAuthenticator.Failure.badSetupCode, variant: .beta)
        guard case .bytes(let buffer) = response.body else { Issue.record("no body"); return }
        let body = String(decoding: buffer.makeData(), as: UTF8.self)
        #expect(body.contains("Belfry Beta app › Status") && body.contains("belfry-beta web setup-code"))
    }
}

@Suite struct WebSetupTextTests {
    @Test func describesEachState() {
        let available = LocalWebSetupCode(state: .available, code: "1234-5678", passkeys: 0)
        #expect(WebSetupText.describe(available, cli: "belfry-beta") == "setup code 1234-5678 (one use): enter it in the web UI under Add a passkey")
        #expect(WebSetupText.statusRow(available) == "Set up web sign-in: code 1234-5678 (one use)")
        #expect(!WebSetupText.offersNewCode(available))

        let locked = LocalWebSetupCode(state: .locked, code: nil, passkeys: 0)
        #expect(WebSetupText.describe(locked, cli: "belfry-beta").contains("`belfry-beta web setup-code --new`"))
        #expect(WebSetupText.offersNewCode(locked))
        #expect(WebSetupText.offersNewCode(LocalWebSetupCode(state: .used, code: nil, passkeys: 0)))

        let withPasskey = LocalWebSetupCode(state: .available, code: "1234-5678", passkeys: 1)
        #expect(WebSetupText.statusRow(withPasskey) == nil && !WebSetupText.offersNewCode(withPasskey))
        #expect(WebSetupText.statusRow(nil) == nil)
    }

    @Test func notesALocalOnlyOrigin() {
        #expect(WebSetupText.localOnlyNote(origin: "http://localhost:7631") != nil)
        #expect(WebSetupText.localOnlyNote(origin: "http://127.0.0.1:7631") != nil)
        #expect(WebSetupText.localOnlyNote(origin: "https://mini.example.ts.net:7630") == nil)
        #expect(WebSetupText.localOnlyNote(origin: nil) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct WebSetupCodeRouteTests {
    final class Codes: Sendable {
        let auth: WebAuthenticator
        init() throws {
            auth = try WebAuthenticator(configuration: .init(ownerLogin: nil, relyingParty: WebAuthnRelyingParty(id: "localhost", origin: "http://localhost"),
                                                             serverName: "mini", credentialsFile: nil))
        }
        func answer(_ renew: Bool) async -> LocalWebSetupCode {
            renew ? await auth.renewSetupCode() : await auth.setupCodeStatus()
        }
    }

    @Test func theCLIPrintsAndRenewsTheCode() async throws {
        let codes = try Codes()
        let server = try await LocalSocketServer.start(provider: EchoProvider(), webSetupCode: { await codes.answer($0) })
        let cli = AdminCLI(socket: server.path)
        let code = try #require(await codes.auth.currentSetupCode)
        let printed = await cli.run(["web", "setup-code"])
        #expect(printed.exitCode == .ok, "\(printed.stderr)")
        #expect(printed.stdout == "setup code \(code) (one use): enter it in the web UI under Add a passkey\n")

        let renewed = await cli.run(["web", "setup-code", "--new", "--json"])
        let decoded = try BelfryJSON.decoder().decode(LocalWebSetupCode.self, from: Data(renewed.stdout.utf8))
        #expect(decoded.state == .available && decoded.code != code)
        let live = await codes.auth.currentSetupCode
        #expect(decoded.code == live)
        #expect(await cli.run(["web", "nonsense"]).exitCode != .ok)
        try await server.stop()
    }

    @Test func scriptsAgentsAndOtherClientsAreRefused() async throws {
        let codes = try Codes()
        let provider = EchoProvider()
        let server = try await LocalSocketServer.start(provider: provider, webSetupCode: { await codes.answer($0) })

        let script = await AdminCLI(socket: server.path, interactive: false).run(["web", "setup-code"])
        #expect(script.exitCode == .failed && script.stderr.contains("needs a person"))

        do {
            _ = try await UnixSocketLocalTierClient(socketPath: server.path, client: "kolo").webSetupCode(renew: false)
            Issue.record("a non-admin client read the setup code")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("belfry web setup-code"))
        }

        let admin = UnixSocketLocalTierClient(socketPath: server.path, client: BelfryLocalAdmin.client)
        #expect(try await admin.webSetupCode(renew: false).code != nil)
        let agent = try await provider.createLocal(LocalCreateRequest(arguments: ["claude"], purpose: .agent), for: .local("kolo"))
        await provider.setPID(agent.id, getppid())
        let before = await codes.auth.currentSetupCode
        do {
            _ = try await admin.webSetupCode(renew: true)
            Issue.record("a process inside an agent terminal made a setup code")
        } catch LocalTierError.refused(let why) {
            #expect(why.contains("inside agent terminal \(agent.id)"))
        }
        let after = await codes.auth.currentSetupCode
        #expect(after == before)
        try await server.stop()
    }

    @Test func aServerWithoutTheWebUIAnswersConflict() async throws {
        let server = try await LocalSocketServer.start(provider: EchoProvider())
        let admin = UnixSocketLocalTierClient(socketPath: server.path, client: BelfryLocalAdmin.client)
        await #expect(throws: LocalTierError.self) { _ = try await admin.webSetupCode(renew: false) }
        try await server.stop()
    }
}

@Suite struct WebPasskeyStoreTests {
    let rp = WebAuthnRelyingParty(id: "localhost", origin: "http://localhost:7631")

    func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("belfry-passkeys-\(UUID().uuidString)")
    }

    func register(_ auth: WebAuthenticator, _ fake: FakeAuthenticator) async throws -> String {
        let options = try await auth.beginRegistration(cookieHeader: nil, setupCode: await auth.currentSetupCode)
        return try await auth.finishRegistration(fake.registration(options))
    }

    func signIn(_ auth: WebAuthenticator, _ fake: FakeAuthenticator) async throws -> String {
        try await auth.finishSignIn(fake.assertion(await auth.beginSignIn()))
    }

    @Test func aPasskeyThatFailsToSaveIsNeverUsableOrSavedLater() async throws {
        let blocked = folder()
        defer { try? FileManager.default.removeItem(at: blocked) }
        #expect(FileManager.default.createFile(atPath: blocked.path, contents: Data("not a folder".utf8)))
        let configuration = WebAuthenticator.Configuration(ownerLogin: nil, relyingParty: rp, serverName: "mini",
                                                           credentialsFile: blocked.appendingPathComponent("passkeys.json"))
        let auth = try WebAuthenticator(configuration: configuration)
        let rejected = FakeAuthenticator(rpID: rp.id, origin: rp.origin)
        await #expect {
            _ = try await register(auth, rejected)
        } throws: { error in
            guard case .storage = error as? WebAuthenticator.Failure else { return false }
            return true
        }
        #expect(await auth.setupCodeStatus() == LocalWebSetupCode(state: .available, code: await auth.currentSetupCode, passkeys: 0))
        await #expect(throws: WebAuthenticator.Failure.unknownCredential) { _ = try await signIn(auth, rejected) }

        try FileManager.default.removeItem(at: blocked)
        let accepted = FakeAuthenticator(credentialID: Data(repeating: 7, count: 16), rpID: rp.id, origin: rp.origin)
        _ = try await register(auth, accepted)
        #expect(await auth.setupCodeStatus().passkeys == 1)
        await #expect(throws: WebAuthenticator.Failure.unknownCredential) { _ = try await signIn(auth, rejected) }

        let restarted = try WebAuthenticator(configuration: configuration)
        #expect(await restarted.setupCodeStatus().passkeys == 1)
        await #expect(throws: WebAuthenticator.Failure.unknownCredential) { _ = try await signIn(restarted, rejected) }
        _ = try await signIn(restarted, accepted)
    }

    @Test func aTemporaryFileThatCannotBeMadeFailsTheSave() async throws {
        let store = folder()
        defer { try? FileManager.default.removeItem(at: store) }
        try FileManager.default.createDirectory(at: store.appendingPathComponent(".passkeys.json.tmp"), withIntermediateDirectories: true)
        let configuration = WebAuthenticator.Configuration(ownerLogin: nil, relyingParty: rp, serverName: "mini",
                                                           credentialsFile: store.appendingPathComponent("passkeys.json"))
        let auth = try WebAuthenticator(configuration: configuration)
        let fake = FakeAuthenticator(rpID: rp.id, origin: rp.origin)
        await #expect(throws: WebAuthenticator.Failure.self) { _ = try await register(auth, fake) }
        #expect(await auth.setupCodeStatus().passkeys == 0)
        await #expect(throws: WebAuthenticator.Failure.unknownCredential) { _ = try await signIn(auth, fake) }
        let restarted = try WebAuthenticator(configuration: configuration)
        #expect(await restarted.setupCodeStatus().passkeys == 0)
    }
}
