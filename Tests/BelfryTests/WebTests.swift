// WebTests.swift

// The browser UI isn't served on Linux yet (issue 0103), and these drive it with URLSession.
#if os(macOS)
import BelfryProtocol
import BelfryServer
@testable import BelfryWeb
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing

@Suite struct WebAuthnTests {
    let rp = WebAuthnRelyingParty(id: "mini.example.ts.net", origin: "https://mini.example.ts.net:8446")
    var fake: FakeAuthenticator { FakeAuthenticator(rpID: rp.id, origin: rp.origin) }
    let challenge = Data((0..<32).map { UInt8($0 * 3 % 256) })

    func register(_ fake: FakeAuthenticator, clientData: Data? = nil, authData: Data? = nil) throws(WebAuthnRelyingParty.Failure) {
        _ = try rp.verifyRegistration(
            clientDataJSON: clientData ?? fake.clientData("webauthn.create", challenge: Base64URL.encode(challenge)),
            authenticatorData: authData ?? fake.authenticatorData(flags: 0x05, attested: true),
            publicKeyDER: fake.key.publicKey.derRepresentation, algorithm: -7, credentialID: fake.credentialID,
            challenge: challenge)
    }

    @Test func acceptsAValidRegistration() throws {
        try register(fake)
    }

    @Test func refusesTheWrongOriginChallengeOrRP() {
        let fake = self.fake
        #expect(throws: WebAuthnRelyingParty.Failure.clientData("wrong origin")) {
            try register(fake, clientData: fake.clientData("webauthn.create", challenge: Base64URL.encode(challenge), origin: "https://evil.example"))
        }
        #expect(throws: WebAuthnRelyingParty.Failure.clientData("wrong challenge")) {
            try register(fake, clientData: fake.clientData("webauthn.create", challenge: "AAAA"))
        }
        #expect(throws: WebAuthnRelyingParty.Failure.clientData("wrong type")) {
            try register(fake, clientData: fake.clientData("webauthn.get", challenge: Base64URL.encode(challenge)))
        }
        #expect(throws: WebAuthnRelyingParty.Failure.authenticatorData("wrong RP ID")) {
            try register(fake, authData: fake.authenticatorData(flags: 0x05, attested: true, rpID: "evil.example"))
        }
        #expect(throws: WebAuthnRelyingParty.Failure.authenticatorData("user not verified")) {
            try register(fake, authData: fake.authenticatorData(flags: 0x01, attested: true))
        }
    }

    @Test func verifiesAssertionsAndCounters() throws {
        let fake = self.fake
        let client = fake.clientData("webauthn.get", challenge: Base64URL.encode(challenge))
        let authData = fake.authenticatorData(flags: 0x05, count: 7, attested: false)
        let signature = try fake.key.signature(for: authData + Data(SHA256.hash(data: client))).derRepresentation
        let count = try rp.verifyAssertion(clientDataJSON: client, authenticatorData: authData, signature: signature,
                                           publicKey: fake.key.publicKey, challenge: challenge, storedSignCount: 3)
        #expect(count == 7)
        #expect(throws: WebAuthnRelyingParty.Failure.replayedCounter) {
            _ = try rp.verifyAssertion(clientDataJSON: client, authenticatorData: authData, signature: signature,
                                       publicKey: fake.key.publicKey, challenge: challenge, storedSignCount: 7)
        }
        #expect(throws: WebAuthnRelyingParty.Failure.badSignature) {
            _ = try rp.verifyAssertion(clientDataJSON: client, authenticatorData: authData, signature: signature,
                                       publicKey: P256.Signing.PrivateKey().publicKey, challenge: challenge, storedSignCount: 0)
        }
    }

    @Test func setupCodeGatesTheFirstPasskey() async throws {
        let auth = try WebAuthenticator(configuration: .init(ownerLogin: "owner@test", relyingParty: rp, serverName: "mini", credentialsFile: nil))
        await #expect(throws: WebAuthenticator.Failure.badSetupCode) {
            _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: nil)
        }
        let fake = self.fake
        let code = try #require(await auth.currentSetupCode)
        let options = try await auth.beginRegistration(cookieHeader: nil, setupCode: code)
        let token = try await auth.finishRegistration(fake.registration(options))
        #expect(await auth.isSignedIn(cookieHeader: "a=b; \(WebAuthenticator.cookieName)=\(token)"))
        #expect(await auth.currentSetupCode == nil)

        let signIn = await auth.beginSignIn()
        #expect(signIn.allowCredentials == [Base64URL.encode(fake.credentialID)])
        let second = try await auth.finishSignIn(fake.assertion(signIn))
        #expect(await auth.isSignedIn(cookieHeader: "\(WebAuthenticator.cookieName)=\(second)"))

        let impostor = self.fake
        let again = await auth.beginSignIn()
        await #expect(throws: WebAuthenticator.Failure.self) {
            _ = try await auth.finishSignIn(impostor.assertion(again))
        }
        #expect(await auth.isSignedIn(cookieHeader: "\(WebAuthenticator.cookieName)=forged") == false)
    }

    @Test func wrongCodesDisableSetup() async throws {
        let auth = try WebAuthenticator(configuration: .init(ownerLogin: nil, relyingParty: rp, serverName: "mini", credentialsFile: nil))
        for _ in 0..<WebAuthenticator.maxSetupAttempts {
            await #expect(throws: WebAuthenticator.Failure.badSetupCode) {
                _ = try await auth.beginRegistration(cookieHeader: nil, setupCode: "0000-0000x")
            }
        }
        #expect(await auth.currentSetupCode == nil)
    }

    @Test func passkeysPersist() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("passkeys.json")
        let configuration = WebAuthenticator.Configuration(ownerLogin: nil, relyingParty: rp, serverName: "mini", credentialsFile: file)
        let first = try WebAuthenticator(configuration: configuration)
        let options = try await first.beginRegistration(cookieHeader: nil, setupCode: await first.currentSetupCode)
        _ = try await first.finishRegistration(fake.registration(options))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let second = try WebAuthenticator(configuration: configuration)
        #expect(await second.status(cookieHeader: nil).passkeyCount == 1)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct WebServerTests {
    let owner = "owner@test"

    struct Running {
        let port: UInt16
        let origin: String
        let auth: WebAuthenticator
        let stop: AsyncStream<Void>.Continuation
        let task: Task<Void, any Error>
    }

    // The origin is fixed before the port is known; the gate compares against it verbatim.
    func start(limits: TerminalLimits = TerminalLimits(), origin: String = "https://mini.example.ts.net:8446",
               ownerLogin: String? = "owner@test") async throws -> Running {
        let (listening, listened) = AsyncStream<[String]>.makeStream()
        let (stopSignal, stop) = AsyncStream<Void>.makeStream()
        let auth = try WebAuthenticator(configuration: .init(
            ownerLogin: ownerLogin, relyingParty: WebAuthnRelyingParty(id: URL(string: origin)!.host!, origin: origin),
            serverName: "mini", credentialsFile: nil))
        let server = try BelfryWebServer(configuration: .init(limits: limits), provider: EchoProvider(), authenticator: auth)
        let task = Task {
            try await server.run(onListening: { listened.yield($0) }) { for await _ in stopSignal { return } }
        }
        var iterator = listening.makeAsyncIterator()
        guard let address = await iterator.next()?.first, let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
            task.cancel()
            throw LoopbackError.notListening
        }
        return Running(port: port, origin: origin, auth: auth, stop: stop, task: task)
    }

    func request(_ server: Running, _ method: String, _ path: String, login: String?, cookie: String? = nil,
                 origin: String? = nil, body: Data? = nil) async throws -> (Int, Data, String?) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        if let login { request.setValue(login, forHTTPHeaderField: "Tailscale-User-Login") }
        if let cookie { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (http.statusCode, data, http.value(forHTTPHeaderField: "Set-Cookie"))
    }

    /// Enrolls a software passkey with the setup code and returns the session cookie.
    func signIn(_ server: Running) async throws -> String {
        try #require(await signInWithSetCookie(server).split(separator: ";").first.map(String.init))
    }

    /// Enrolls a software passkey with the setup code and returns the whole `Set-Cookie` value.
    func signInWithSetCookie(_ server: Running) async throws -> String {
        let fake = FakeAuthenticator(rpID: URL(string: server.origin)!.host!, origin: server.origin)
        let code = try #require(await server.auth.currentSetupCode)
        let (_, optionsData, _) = try await request(server, "POST", "/api/passkeys/register/options", login: owner,
                                                    origin: server.origin, body: Data(#"{"setupCode":"\#(code)"}"#.utf8))
        let options = try JSONDecoder().decode(WebAuthenticator.RegistrationOptions.self, from: optionsData)
        let (_, _, setCookie) = try await request(server, "POST", "/api/passkeys/register", login: owner, origin: server.origin,
                                                  body: try JSONEncoder().encode(fake.registration(options)))
        return try #require(setCookie)
    }

    /// Issue 0036: WebKit drops a `__Host-` cookie set over http://localhost, so `--local-only`
    /// never stayed signed in. A plain-http loopback origin gets a `Secure` cookie without the prefix.
    @Test func aLocalOnlyServerSignsInWithACookieWebKitKeeps() async throws {
        let server = try await start(origin: "http://localhost:7631", ownerLogin: nil)
        defer { server.stop.finish() }
        let setCookie = try await signInWithSetCookie(server)
        #expect(setCookie.hasPrefix("belfry="))
        #expect(!setCookie.contains("__Host-"))
        for attribute in ["Secure", "HttpOnly", "SameSite=Strict", "Path=/"] { #expect(setCookie.contains(attribute)) }
        let cookie = try #require(setCookie.split(separator: ";").first.map(String.init))

        let (_, session, _) = try await request(server, "GET", "/api/session", login: nil, cookie: cookie)
        #expect(try JSONDecoder().decode(WebAuthenticator.Status.self, from: session).signedIn)
        #expect(try await request(server, "GET", "/api/terminals", login: nil, cookie: cookie).0 == 200)
        let token = String(cookie.dropFirst("belfry=".count))
        #expect(try await request(server, "GET", "/api/terminals", login: nil, cookie: "__Host-belfry=\(token)").0 == 401)

        let (signedOut, _, cleared) = try await request(server, "POST", "/api/signout", login: nil, cookie: cookie, origin: server.origin)
        #expect(signedOut == 204)
        #expect(cleared?.hasPrefix("belfry=;") == true)
        #expect(try await request(server, "GET", "/api/terminals", login: nil, cookie: cookie).0 == 401)
        server.stop.yield()
        try await server.task.value
    }

    @Test func onlyPlainHTTPLoopbackOriginsDropTheHostPrefix() {
        for origin in ["http://localhost:7631", "http://127.0.0.1:7631", "http://[::1]:7631", "HTTP://LOCALHOST"] {
            #expect(WebAuthenticator.sessionCookieName(origin: origin) == "belfry", "\(origin)")
        }
        for origin in ["https://localhost:7631", "https://mini.example.ts.net:8446", "http://mini.example.ts.net",
                       "http://localhost.evil.example", "not a url"] {
            #expect(WebAuthenticator.sessionCookieName(origin: origin) == "__Host-belfry", "\(origin)")
        }
    }

    func streamRequest(_ server: Running, terminal: String, cookie: String?) -> URLRequest {
        var stream = URLRequest(url: URL(string: "ws://127.0.0.1:\(server.port)/api/stream?terminal=\(terminal)&role=controller")!)
        stream.setValue(owner, forHTTPHeaderField: "Tailscale-User-Login")
        if let cookie { stream.setValue(cookie, forHTTPHeaderField: "Cookie") }
        stream.setValue(server.origin, forHTTPHeaderField: "Origin")
        return stream
    }

    @Test func streamsNeedASessionBeforeTheUpgrade() async throws {
        let server = try await start()
        defer { server.stop.finish() }
        let socket = URLSession.shared.webSocketTask(with: streamRequest(server, terminal: "t1", cookie: nil))
        socket.resume()
        await #expect(throws: (any Error).self) { _ = try await socket.receive() }
        #expect((socket.response as? HTTPURLResponse)?.statusCode == 401)
        server.stop.yield()
        try await server.task.value
    }

    @Test func signingOutEndsLiveStreams() async throws {
        let server = try await start()
        defer { server.stop.finish() }
        let cookie = try await signIn(server)
        let (_, info, _) = try await request(server, "POST", "/api/terminals", login: owner, cookie: cookie, origin: server.origin,
                                             body: Data(#"{"columns":80,"rows":24,"pixelWidth":0,"pixelHeight":0}"#.utf8))
        let terminal = try BelfryJSON.decoder().decode(TerminalInfo.self, from: info)
        let socket = URLSession.shared.webSocketTask(with: streamRequest(server, terminal: terminal.id, cookie: cookie))
        socket.resume()
        var opening: [StreamFrame] = []
        while opening.last != .geometry(TerminalGrid(columns: 80, rows: 24)) {
            guard case .data(let data) = try await socket.receive() else { continue }
            opening.append(try StreamFrame(decoding: data))
        }
        #expect(try await request(server, "POST", "/api/signout", login: owner, cookie: cookie, origin: server.origin).0 == 204)
        await #expect(throws: (any Error).self) {
            while true { _ = try await socket.receive() }
        }
        #expect(socket.closeCode == .policyViolation)
        server.stop.yield()
        try await server.task.value
    }

    @Test func responsesCarrySecurityHeaders() async throws {
        let server = try await start()
        defer { server.stop.finish() }
        var page = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!)
        page.setValue(owner, forHTTPHeaderField: "Tailscale-User-Login")
        let (_, response) = try await URLSession.shared.data(for: page)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("frame-ancestors 'none'") == true)
        #expect(http.value(forHTTPHeaderField: "X-Frame-Options") == "DENY")
        #expect(http.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
        #expect(http.value(forHTTPHeaderField: "Strict-Transport-Security") != nil)
        #expect(http.value(forHTTPHeaderField: "Cross-Origin-Opener-Policy") == "same-origin")
        server.stop.yield()
        try await server.task.value
    }

    /// The tab shows Belfry's icon: the page links it, and `/favicon.ico` answers for browsers
    /// that ask on their own. Like every route, only for the owner.
    @Test func thePageHasAFavicon() async throws {
        let server = try await start()
        defer { server.stop.finish() }
        let page = String(decoding: try await request(server, "GET", "/", login: owner).1, as: UTF8.self)
        // Versioned, so a browser that cached "no icon" for these URLs (before 0.2.3) asks again.
        for path in ["/assets/icons/favicon-32.png?v=2", "/assets/icons/icon-256.png?v=2", "/assets/icons/apple-touch-icon.png?v=2"] {
            #expect(page.contains("href=\"\(path)\""))
            let (status, body, _) = try await request(server, "GET", path, login: owner)
            #expect(status == 200)
            #expect(body.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
        for path in ["/favicon.ico", "/apple-touch-icon.png", "/apple-touch-icon-precomposed.png"] {
            let (status, body, _) = try await request(server, "GET", path, login: owner)
            #expect(status == 200 && body.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
        #expect(try await request(server, "GET", "/favicon.ico", login: nil).0 == 403)
    }

    /// Issue 0149: the Terminals table stays inside its card. It sits in a scroll container and
    /// uses a fixed layout, so long names and folders truncate instead of widening the table.
    @Test func theTerminalsTableFitsItsCard() async throws {
        let server = try await start()
        defer { server.stop.finish() }
        let page = String(decoding: try await request(server, "GET", "/", login: owner).1, as: UTF8.self)
        #expect(page.contains("<div class=\"table-wrap\">"))
        #expect(page.contains("<table class=\"terminals\">"))
        let (status, body, _) = try await request(server, "GET", "/assets/app.css", login: owner)
        #expect(status == 200)
        let css = String(decoding: body, as: UTF8.self)
        #expect(css.contains(".table-wrap { overflow-x: auto;"))
        #expect(css.contains("table.terminals { table-layout: fixed;"))
        #expect(css.contains("text-overflow: ellipsis; white-space: nowrap;"))
    }

    @Test func onlyTheSignedInOwnerGetsIn() async throws {
        let server = try await start()
        defer { server.stop.finish() }

        #expect(try await request(server, "GET", "/api/session", login: nil).0 == 403)
        #expect(try await request(server, "GET", "/api/session", login: "someone@else").0 == 403)
        #expect(try await request(server, "GET", "/", login: nil).0 == 403)
        let (status, page, _) = try await request(server, "GET", "/", login: owner)
        #expect(status == 200)
        #expect(String(decoding: page, as: UTF8.self).contains("/assets/app.js"))
        #expect(try await request(server, "GET", "/assets/vendor/xterm.js", login: owner).0 == 200)
        #expect(try await request(server, "GET", "/api/terminals", login: owner).0 == 401)
        #expect(try await request(server, "POST", "/api/terminals", login: owner, body: Data("{}".utf8)).0 == 403)

        let fake = FakeAuthenticator(rpID: "mini.example.ts.net", origin: server.origin)
        let code = try #require(await server.auth.currentSetupCode)
        let (optionsStatus, optionsData, _) = try await request(
            server, "POST", "/api/passkeys/register/options", login: owner, origin: server.origin,
            body: Data(#"{"setupCode":"\#(code)"}"#.utf8))
        #expect(optionsStatus == 200)
        let options = try JSONDecoder().decode(WebAuthenticator.RegistrationOptions.self, from: optionsData)
        let (registered, _, setCookie) = try await request(
            server, "POST", "/api/passkeys/register", login: owner, origin: server.origin,
            body: try JSONEncoder().encode(fake.registration(options)))
        #expect(registered == 204)
        let cookie = try #require(setCookie?.split(separator: ";").first.map(String.init))
        #expect(setCookie?.hasPrefix("__Host-belfry=") == true)
        #expect(setCookie?.contains("Secure") == true)
        #expect(setCookie?.contains("HttpOnly") == true)
        #expect(setCookie?.contains("SameSite=Strict") == true)

        #expect(try await request(server, "GET", "/api/terminals", login: owner, cookie: cookie).0 == 200)
        #expect(try await request(server, "GET", "/api/terminals", login: "someone@else", cookie: cookie).0 == 403)
        #expect(try await request(server, "POST", "/api/terminals", login: owner, cookie: cookie,
                                  origin: "https://evil.example", body: Data("{}".utf8)).0 == 403)
        let (created, info, _) = try await request(server, "POST", "/api/terminals", login: owner, cookie: cookie,
                                                   origin: server.origin, body: Data(#"{"columns":80,"rows":24,"pixelWidth":0,"pixelHeight":0}"#.utf8))
        #expect(created == 201)
        let terminal = try BelfryJSON.decoder().decode(TerminalInfo.self, from: info)

        var stream = URLRequest(url: URL(string: "ws://127.0.0.1:\(server.port)/api/stream?terminal=\(terminal.id)&role=controller")!)
        stream.setValue(owner, forHTTPHeaderField: "Tailscale-User-Login")
        stream.setValue(cookie, forHTTPHeaderField: "Cookie")
        stream.setValue(server.origin, forHTTPHeaderField: "Origin")
        let socket = URLSession.shared.webSocketTask(with: stream)
        socket.resume()
        var kinds: [StreamFrame] = []
        while kinds.count < 3 {
            guard case .data(let data) = try await socket.receive() else { continue }
            kinds.append(try StreamFrame(decoding: data))
        }
        #expect(kinds == [.geometry(TerminalGrid(columns: 80, rows: 24)), .replayEnd, .geometry(TerminalGrid(columns: 80, rows: 24))])
        socket.cancel(with: .normalClosure, reason: nil)

        server.stop.yield()
        try await server.task.value
    }
}
#endif
