// AccountTests.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import CryptoKit
import Foundation
import Security
import Synchronization
import Testing

/// An OpenID Connect issuer in the test process: signing keys, a JWKS it serves through an
/// injected fetcher (no network), and tokens signed on demand against a `ManualClock`.
final class FakeIssuer: Sendable {
    enum SigningKey: @unchecked Sendable {
        case es256(kid: String, P256.Signing.PrivateKey)
        case rs256(kid: String, SecKey)

        var kid: String {
            switch self {
            case .es256(let kid, _), .rs256(let kid, _): kid
            }
        }
    }

    static let issuer = "https://id.example.test"
    static let audience = "belfry-test"
    static let owner = "owner-123"

    let clock: ManualClock
    private let published: Mutex<[SigningKey]>
    private let reachable = Mutex(true)
    private let fetches = Mutex(0)

    init(clock: ManualClock, keys: [SigningKey]? = nil) {
        self.clock = clock
        self.published = Mutex(keys ?? [.es256(kid: "ec-1", P256.Signing.PrivateKey())])
    }

    var keys: [SigningKey] { published.withLock { $0 } }
    var fetchCount: Int { fetches.withLock { $0 } }
    func publish(_ keys: [SigningKey]) { published.withLock { $0 = keys } }
    func setReachable(_ value: Bool) { reachable.withLock { $0 = value } }

    var fetch: JWKSCache.Fetch {
        { @Sendable [self] in
            fetches.withLock { $0 += 1 }
            guard reachable.withLock({ $0 }) else { throw URLError(.cannotConnectToHost) }
            return try jwks()
        }
    }

    func jwks() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["keys": keys.map(Self.jwk)])
    }

    static func jwk(_ key: SigningKey) -> [String: Any] {
        switch key {
        case .es256(let kid, let privateKey):
            let raw = privateKey.publicKey.rawRepresentation
            return ["kty": "EC", "crv": "P-256", "kid": kid, "use": "sig", "alg": "ES256",
                    "x": raw.prefix(32).base64URL, "y": raw.suffix(32).base64URL]
        case .rs256(let kid, let privateKey):
            let (n, e) = rsaComponents(SecKeyCopyPublicKey(privateKey)!)
            return ["kty": "RSA", "kid": kid, "use": "sig", "alg": "RS256", "n": n.base64URL, "e": e.base64URL]
        }
    }

    static func rsaKey(bits: Int = 2048) -> SecKey {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: bits]
        return SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
    }

    /// Modulus and exponent from the PKCS #1 `RSAPublicKey` Security exports.
    static func rsaComponents(_ key: SecKey) -> (Data, Data) {
        let der = [UInt8](SecKeyCopyExternalRepresentation(key, nil)! as Data)
        var index = 0
        func readLength() -> Int {
            let first = Int(der[index]); index += 1
            guard first & 0x80 != 0 else { return first }
            var length = 0
            for _ in 0..<(first & 0x7F) { length = length << 8 | Int(der[index]); index += 1 }
            return length
        }
        func readInteger() -> Data {
            index += 1
            let length = readLength()
            defer { index += length }
            return Data(der[index..<index + length])
        }
        index += 1
        _ = readLength()
        return (readInteger(), readInteger())
    }

    /// Standard claims for the owner, signed in now, valid five minutes; `change` edits them.
    func token(key: SigningKey? = nil, header: [String: Any]? = nil,
               _ change: (inout [String: Any]) -> Void = { _ in }) -> String {
        let key = key ?? keys[0]
        let now = clock.now.timeIntervalSince1970
        var claims: [String: Any] = ["iss": Self.issuer, "aud": Self.audience, "sub": Self.owner,
                                     "iat": now, "exp": now + 300, "auth_time": now]
        change(&claims)
        let algorithm: String
        switch key {
        case .es256: algorithm = "ES256"
        case .rs256: algorithm = "RS256"
        }
        let headerJSON = header ?? ["alg": algorithm, "kid": key.kid, "typ": "JWT"]
        let input = (try! JSONSerialization.data(withJSONObject: headerJSON)).base64URL + "."
            + (try! JSONSerialization.data(withJSONObject: claims)).base64URL
        let signature: Data
        switch key {
        case .es256(_, let privateKey):
            signature = try! privateKey.signature(for: Data(input.utf8)).rawRepresentation
        case .rs256(_, let privateKey):
            signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil)! as Data
        }
        return input + "." + signature.base64URL
    }

    func binding(store: any AccountStore = InMemoryAccountStore(), recentSignIn: TimeInterval = 600) -> AccountBinding {
        AccountBinding(configuration: OIDCConfiguration(issuer: Self.issuer, audience: Self.audience, recentSignIn: recentSignIn),
                       store: store, fetch: fetch, now: { [clock] in clock.now })
    }

    /// A binding with the owner already recorded.
    func boundBinding(store: any AccountStore = InMemoryAccountStore()) throws -> AccountBinding {
        try store.update { $0.owner = AccountOwner(issuer: Self.issuer, subject: Self.owner) }
        return binding(store: store)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The `AccountError` `work` throws, nil when it succeeds.
func outcome(_ work: () async throws -> Void) async -> AccountError? {
    do { try await work() } catch { return error as? AccountError ?? .malformedKeySet }
    return nil
}

@Suite struct JWTTests {
    let clock = ManualClock()

    @Test func parsesHeaderAndClaims() throws {
        let issuer = FakeIssuer(clock: clock)
        let token = try JWT(compact: issuer.token { $0["aud"] = ["a", FakeIssuer.audience]; $0["azp"] = "a"; $0["nbf"] = 5 })
        #expect(token.header == JWT.Header(algorithm: "ES256", keyID: "ec-1"))
        #expect(token.claims.issuer == FakeIssuer.issuer)
        #expect(token.claims.subject == FakeIssuer.owner)
        #expect(token.claims.audience == ["a", FakeIssuer.audience])
        #expect(token.claims.authorizedParty == "a")
        #expect(token.claims.notBefore == Date(timeIntervalSince1970: 5))
        #expect(token.claims.expiresAt == clock.now.addingTimeInterval(300))
        #expect(token.claims.authTime == clock.now)
        #expect(try JWT(compact: issuer.token { $0["aud"] = "one" }).claims.audience == ["one"])
    }

    @Test func refusesMalformedTokens() {
        let issuer = FakeIssuer(clock: clock)
        let good = issuer.token()
        let parts = good.split(separator: ".").map(String.init)
        let header = Data(#"{"alg":"ES256"}"#.utf8).base64URL
        for bad in ["", "a.b", parts[0] + "." + parts[1], good + ".x", "!!." + parts[1] + "." + parts[2],
                    Data("not json".utf8).base64URL + "." + parts[1] + "." + parts[2],
                    header + "." + Data(#"{"exp":true}"#.utf8).base64URL + "." + parts[2],
                    parts[0] + "=." + parts[1] + "." + parts[2],
                    String(repeating: "a", count: JWT.maximumLength + 1)] {
            #expect(throws: AccountError.malformedToken) { try JWT(compact: bad) }
        }
    }

    @Test func verifiesES256() throws {
        let issuer = FakeIssuer(clock: clock)
        let keys = try JWK.set(from: issuer.jwks())
        let token = try JWT(compact: issuer.token())
        #expect(keys.count == 1 && keys[0].verifies(token))
        let tampered = try JWT(compact: issuer.token().replacingFirstSegment(1, with: issuer.token { $0["sub"] = "mallory" }))
        #expect(!keys[0].verifies(tampered))
        let stranger = FakeIssuer(clock: clock)
        #expect(!keys[0].verifies(try JWT(compact: stranger.token())))
    }

    @Test func verifiesRS256() throws {
        let key = FakeIssuer.SigningKey.rs256(kid: "rsa-1", FakeIssuer.rsaKey())
        let issuer = FakeIssuer(clock: clock, keys: [key])
        let keys = try JWK.set(from: issuer.jwks())
        let token = try JWT(compact: issuer.token())
        #expect(keys.count == 1 && keys[0].keyAlgorithm == .rs256 && keys[0].verifies(token))
        let tampered = try JWT(compact: issuer.token().replacingFirstSegment(1, with: issuer.token { $0["sub"] = "mallory" }))
        #expect(!keys[0].verifies(tampered))
        // An RS256 key never checks an ES256 token, whatever the bytes.
        let ec = FakeIssuer(clock: clock)
        #expect(!keys[0].verifies(try JWT(compact: ec.token())))
    }

    @Test func keySetSkipsKeysBelfryCantUse() throws {
        let ec = FakeIssuer.jwk(.es256(kid: "ec", P256.Signing.PrivateKey()))
        var encryption = ec
        encryption["use"] = "enc"
        var p384 = ec
        p384["crv"] = "P-384"
        var mislabelled = ec
        mislabelled["alg"] = "RS256"
        let small = FakeIssuer.jwk(.rs256(kid: "small", FakeIssuer.rsaKey(bits: 1024)))
        let okp: [String: Any] = ["kty": "OKP", "crv": "Ed25519", "x": "AAAA"]
        let data = try JSONSerialization.data(withJSONObject: ["keys": [ec, encryption, p384, mislabelled, small, okp]])
        #expect(try JWK.set(from: data).map(\.keyID) == ["ec"])
        #expect(throws: AccountError.malformedKeySet) { try JWK.set(from: Data("{}".utf8)) }
    }

    @Test func challengeHeaderRoundTrips() {
        let stepUp = BelfryAuthChallenge(error: .insufficientUserAuthentication, description: "needs \"recent\" sign-in", maxAge: 600)
        #expect(stepUp.headerValue
                    == #"Bearer realm="Belfry", error="insufficient_user_authentication", error_description="needs recent sign-in", max_age=600"#)
        #expect(BelfryAuthChallenge(headerValue: stepUp.headerValue)
                    == BelfryAuthChallenge(error: .insufficientUserAuthentication, description: "needs recent sign-in", maxAge: 600))
        #expect(BelfryAuthChallenge(headerValue: #"Bearer realm="Belfry""#) == BelfryAuthChallenge())
        #expect(BelfryAuthChallenge(headerValue: #"Basic realm="x""#) == nil)
    }
}

extension String {
    /// This token with segment `index` taken from `other`, so the signature no longer matches.
    func replacingFirstSegment(_ index: Int, with other: String) -> String {
        var parts = split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        parts[index] = other.split(separator: ".", omittingEmptySubsequences: false).map(String.init)[index]
        return parts.joined(separator: ".")
    }
}

@Suite(.timeLimit(.minutes(1))) struct AccountBindingTests {
    let clock = ManualClock()

    @Test func bindingRecordsTheOwnerFromARecentSignIn() async throws {
        let issuer = FakeIssuer(clock: clock)
        let store = InMemoryAccountStore()
        let binding = issuer.binding(store: store)
        #expect(binding.owner == nil)
        #expect(await outcome { try await binding.verify(issuer.token(), need: .signedIn) } == .noOwner)
        #expect(await outcome {
            _ = try await binding.bindOwner(token: issuer.token { $0["auth_time"] = clock.now.timeIntervalSince1970 - 3600 })
        } == .signInTooOld(maxAge: 600))
        let owner = try await binding.bindOwner(token: issuer.token())
        #expect(owner == AccountOwner(issuer: FakeIssuer.issuer, subject: FakeIssuer.owner))
        #expect(store.load().owner == owner)
        #expect(store.load().jwks != nil)
        #expect(await outcome { try await binding.verify(issuer.token(), need: .recentSignIn) } == nil)
        try binding.unbindOwner()
        #expect(await outcome { try await binding.verify(issuer.token(), need: .signedIn) } == .noOwner)
    }

    @Test func checksIssuerAudienceSubjectAndAlgorithm() async throws {
        let issuer = FakeIssuer(clock: clock)
        let binding = try issuer.boundBinding()
        func check(_ token: String) async -> AccountError? {
            await outcome { try await binding.verify(token, need: .signedIn) }
        }
        #expect(await check(issuer.token()) == nil)
        #expect(await outcome { try await binding.verify(nil, need: .signedIn) } == .missingToken)
        #expect(await check("garbage") == .malformedToken)
        #expect(await check(issuer.token { $0["iss"] = "https://evil.example" }) == .wrongIssuer)
        #expect(await check(issuer.token { $0["aud"] = "someone-else" }) == .wrongAudience)
        #expect(await check(issuer.token { $0["aud"] = ["someone-else", FakeIssuer.audience] }) == nil)
        #expect(await check(issuer.token { $0["aud"] = ["someone-else", FakeIssuer.audience]; $0["azp"] = "someone-else" })
                    == .wrongAudience)
        #expect(await check(issuer.token { $0["sub"] = "mallory" }) == .notOwner)
        #expect(await check(issuer.token { $0["exp"] = nil }) == .malformedToken)
        #expect(await check(issuer.token(header: ["alg": "none"])) == .unsupportedAlgorithm("none"))
        #expect(await check(issuer.token(header: ["alg": "HS256", "kid": "ec-1"])) == .unsupportedAlgorithm("HS256"))
        let forged = issuer.token().replacingFirstSegment(1, with: issuer.token { $0["exp"] = clock.now.timeIntervalSince1970 + 86_400 })
        #expect(await check(forged) == .badSignature)
        let stranger = FakeIssuer(clock: clock, keys: [.es256(kid: "ec-1", P256.Signing.PrivateKey())])
        #expect(await check(stranger.token()) == .badSignature)
    }

    @Test func expiryAndNotBeforeAllowTheClockSkew() async throws {
        let issuer = FakeIssuer(clock: clock)
        let binding = try issuer.boundBinding()
        let token = issuer.token()
        clock.advance(300 + 59)
        #expect(await outcome { try await binding.verify(token, need: .signedIn) } == nil)
        clock.advance(1)
        #expect(await outcome { try await binding.verify(token, need: .signedIn) } == .expired)
        let now = clock.now.timeIntervalSince1970
        #expect(await outcome { try await binding.verify(issuer.token { $0["nbf"] = now + 30 }, need: .signedIn) } == nil)
        #expect(await outcome { try await binding.verify(issuer.token { $0["nbf"] = now + 120 }, need: .signedIn) } == .notYetValid)
        #expect(await outcome { try await binding.verify(issuer.token { $0["iat"] = now + 120 }, need: .signedIn) } == .notYetValid)
    }

    @Test func stepUpNeedsARecentSignIn() async throws {
        let issuer = FakeIssuer(clock: clock)
        let binding = try issuer.boundBinding()
        let now = clock.now.timeIntervalSince1970
        let twelveMinutes = issuer.token { $0["auth_time"] = now - 720 }
        #expect(await outcome { try await binding.verify(twelveMinutes, need: .signedIn) } == nil)
        #expect(await outcome { try await binding.verify(twelveMinutes, need: .recentSignIn) } == .signInTooOld(maxAge: 600))
        let noAuthTime = issuer.token { $0["auth_time"] = nil }
        #expect(await outcome { try await binding.verify(noAuthTime, need: .recentSignIn) } == .signInTooOld(maxAge: 600))
        let nineMinutes = issuer.token { $0["auth_time"] = now - 540 }
        #expect(await outcome { try await binding.verify(nineMinutes, need: .recentSignIn) } == nil)
    }

    @Test func rotatedKeysAreRefetchedAtMostOncePerInterval() async throws {
        let issuer = FakeIssuer(clock: clock)
        let binding = try issuer.boundBinding()
        #expect(await outcome { try await binding.verify(issuer.token(), need: .signedIn) } == nil)
        #expect(issuer.fetchCount == 1)
        #expect(await outcome { try await binding.verify(issuer.token(), need: .signedIn) } == nil)
        #expect(issuer.fetchCount == 1)

        let rotated = FakeIssuer.SigningKey.rs256(kid: "rsa-2", FakeIssuer.rsaKey())
        issuer.publish([rotated])
        // Within a minute of the last fetch, an unknown kid doesn't reach the issuer.
        #expect(await outcome { try await binding.verify(issuer.token(key: rotated), need: .signedIn) } == .unknownKey)
        #expect(issuer.fetchCount == 1)
        clock.advance(61)
        #expect(await outcome { try await binding.verify(issuer.token(key: rotated), need: .signedIn) } == nil)
        #expect(issuer.fetchCount == 2)
        // A forged kid is refused and rate-limited too.
        let forged = FakeIssuer.SigningKey.es256(kid: "nope", P256.Signing.PrivateKey())
        #expect(await outcome { try await binding.verify(issuer.token(key: forged), need: .signedIn) } == .unknownKey)
        #expect(await outcome { try await binding.verify(issuer.token(key: forged), need: .signedIn) } == .unknownKey)
        #expect(issuer.fetchCount == 2)
    }

    @Test func offlineTheCachedKeysWorkUntilTheTokenExpires() async throws {
        let issuer = FakeIssuer(clock: clock)
        let store = InMemoryAccountStore()
        let binding = try issuer.boundBinding(store: store)
        let token = issuer.token()
        #expect(await outcome { try await binding.verify(token, need: .signedIn) } == nil)
        issuer.setReachable(false)
        clock.advance(4000)
        let later = issuer.token()
        // Past the refresh interval the cache tries the issuer, fails, and keeps its keys.
        #expect(await outcome { try await binding.verify(later, need: .signedIn) } == nil)
        #expect(issuer.fetchCount == 2)
        #expect(await outcome { try await binding.verify(token, need: .signedIn) } == .expired)

        // A restart while offline uses the key set the store kept.
        let restarted = issuer.binding(store: store)
        #expect(await outcome { try await restarted.verify(issuer.token(), need: .signedIn) } == nil)

        // Never having fetched the keys, nothing verifies.
        let fresh = try issuer.boundBinding()
        #expect(await outcome { try await fresh.verify(issuer.token(), need: .signedIn) } == .issuerUnreachable)
    }

    @Test func fileStorePersistsTheRecord() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-account-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "account.json")
        let store = try FileAccountStore(url: url)
        #expect(store.load() == AccountRecord())
        try store.update { $0 = AccountRecord(owner: AccountOwner(issuer: "https://i", subject: "s"), jwks: Data("{}".utf8)) }
        #expect(try FileAccountStore(url: url).load() == store.load())
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        try Data("nope".utf8).write(to: url)
        #expect(throws: FileAccountStore.Error.self) { try FileAccountStore(url: url) }
    }

    @Test func fileStoreRefusesAFileItCantReadAndNeverReplacesIt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-account-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "account.json")
        try FileAccountStore(url: url).update { $0.owner = AccountOwner(issuer: "https://i", subject: "s") }
        let before = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        #expect(throws: FileAccountStore.Error.self) { try FileAccountStore(url: url) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == before)

        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(throws: FileAccountStore.Error.self) { try FileAccountStore(url: url) }
    }

    @Test func aFailedAccountWriteThrowsAndChangesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "belfry-account-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "account.json")
        let store = try FileAccountStore(url: url)
        let owner = AccountOwner(issuer: FakeIssuer.issuer, subject: FakeIssuer.owner)
        try store.update { $0.owner = owner }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        #expect(throws: FileAccountStore.Error.self) { try store.update { $0.owner = nil } }
        #expect(store.load().owner == owner)
        let binding = FakeIssuer(clock: clock).binding(store: store)
        #expect(throws: AccountError.self) { try binding.unbindOwner() }
        #expect(binding.owner == owner)
    }

    @Test func eachRouteNeedsTheRightSignIn() {
        #expect(AccountGate.need(method: .get, path: BelfryPaths.info, query: "") == nil)
        #expect(AccountGate.need(method: .get, path: BelfryPaths.terminals, query: "") == .signedIn)
        #expect(AccountGate.need(method: .get, path: BelfryPaths.device, query: "") == .signedIn)
        #expect(AccountGate.need(method: .post, path: BelfryPaths.pairing, query: "") == .signedIn)
        #expect(AccountGate.need(method: .post, path: BelfryPaths.terminals, query: "") == .recentSignIn)
        #expect(AccountGate.need(method: .delete, path: BelfryPaths.terminal("t"), query: "") == .recentSignIn)
        #expect(AccountGate.need(method: .post, path: BelfryPaths.forget("t"), query: "") == .recentSignIn)
        #expect(AccountGate.need(method: .get, path: BelfryPaths.stream, query: "terminal=t&role=observer") == .signedIn)
        #expect(AccountGate.need(method: .get, path: BelfryPaths.stream, query: "terminal=t") == .signedIn)
        #expect(AccountGate.need(method: .get, path: BelfryPaths.stream, query: "terminal=t&role=controller") == .recentSignIn)
        #expect(AccountGate.bearerToken("Bearer abc") == "abc")
        #expect(AccountGate.bearerToken("bearer  abc ") == "abc")
        #expect(AccountGate.bearerToken("Basic abc") == nil)
        #expect(AccountGate.bearerToken(nil) == nil)
    }
}

/// The tokens a host app would hand out: a stale sign-in until a fresh one is asked for.
final class TokenSource: Sendable {
    private let asked = Mutex<[BelfryTokenNeed]>([])
    let issuer: FakeIssuer
    let staleSignIn: Bool
    let subject: String

    init(issuer: FakeIssuer, staleSignIn: Bool = false, subject: String = FakeIssuer.owner) {
        self.issuer = issuer
        self.staleSignIn = staleSignIn
        self.subject = subject
    }

    var needs: [BelfryTokenNeed] { asked.withLock { $0 } }

    var provider: BelfryTokenProvider {
        { @Sendable [self] need in
            asked.withLock { $0.append(need) }
            let now = issuer.clock.now.timeIntervalSince1970
            let fresh = if case .recentSignIn(let maxAge?) = need { maxAge > 0 } else { false }
            return issuer.token { [subject, staleSignIn] in
                $0["sub"] = subject
                if staleSignIn && !fresh { $0["auth_time"] = now - 3600 }
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct AccountEndToEndTests {
    let clock = ManualClock()

    @Test func requestsNeedTheOwnersTokenAndADeviceKey() async throws {
        let issuer = FakeIssuer(clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], account: issuer.boundBinding()) { server in
            let anonymous = server.client(book)
            let info = try await anonymous.info()
            #expect(info.account == AccountRequirements(issuer: FakeIssuer.issuer, audience: FakeIssuer.audience,
                                                        recentSignInSeconds: 600))
            let signIn = BelfryAuthChallenge(description: "sign in: this server needs its owner's token")
            await #expect(throws: BelfryClientError.unauthorized(signIn)) { _ = try await anonymous.terminals() }
            await #expect(throws: BelfryClientError.unauthorized(signIn)) { _ = try await anonymous.create(CreateTerminalRequest()) }

            let tokens = TokenSource(issuer: issuer)
            let client = server.client(book, token: tokens.provider)
            let created = try await client.create(CreateTerminalRequest(command: "echo"))
            #expect(try await client.terminals().map(\.id) == [created.id])
            #expect(tokens.needs == [.recentSignIn(maxAge: nil), .signedIn])
            let controller = FrameReader(client.stream(created.id, role: .controller))
            #expect(try await controller.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await controller.next() == .replayEnd)
            _ = try await controller.next()

            let mallory = server.client(book, token: TokenSource(issuer: issuer, subject: "mallory").provider)
            await #expect(throws: BelfryClientError.unauthorized(
                BelfryAuthChallenge(error: .invalidToken, description: "the token is not the server owner's"))) {
                _ = try await mallory.terminals()
            }

            // The token is not a substitute for the device key: no key, or one that isn't paired,
            // fails the handshake.
            await #expect(throws: (any Error).self) {
                _ = try await server.client(nil, token: tokens.provider).terminals()
            }
            await #expect(throws: (any Error).self) {
                _ = try await server.client(try .ephemeral(name: "stranger"), token: tokens.provider).terminals()
            }

            try server.server.unbindOwner()
            await #expect(throws: BelfryClientError.http(status: 409, message: "not permitted: the server's owner hasn't signed in on it")) {
                _ = try await client.terminals()
            }
            #expect(try await server.server.bindOwner(token: issuer.token()) == AccountOwner(issuer: FakeIssuer.issuer,
                                                                                               subject: FakeIssuer.owner))
            #expect(try await client.terminals().map(\.id) == [created.id])
        }
    }

    @Test func creatingAndControllingNeedARecentSignIn() async throws {
        let issuer = FakeIssuer(clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book], account: issuer.boundBinding()) { server in
            let tokens = TokenSource(issuer: issuer, staleSignIn: true)
            let client = server.client(book, token: tokens.provider)
            // The stale sign-in is refused, and the client retries once with a fresh one.
            let created = try await client.create(CreateTerminalRequest(command: "echo"))
            #expect(tokens.needs == [.recentSignIn(maxAge: nil), .recentSignIn(maxAge: 600)])

            // Observing and listing need only a valid token.
            #expect(try await client.terminals().map(\.id) == [created.id])
            let observer = FrameReader(client.stream(created.id, role: .observer))
            #expect(try await observer.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            #expect(try await observer.next() == .replayEnd)
            _ = try await observer.next()

            // A controller stream isn't retried: it ends with the step-up challenge.
            let controller = FrameReader(client.stream(created.id, role: .controller))
            let stepUp = BelfryAuthChallenge(error: .insufficientUserAuthentication, description: "this needs a recent sign-in",
                                             maxAge: 600)
            await #expect(throws: BelfryClientError.unauthorized(stepUp)) { _ = try await controller.next() }

            // A provider that can't do better gets the challenge.
            let stuck: BelfryTokenProvider = { _ in issuer.token { $0["auth_time"] = clock.now.timeIntervalSince1970 - 3600 } }
            let stale = server.client(book, token: stuck)
            await #expect(throws: BelfryClientError.unauthorized(stepUp)) { try await stale.terminate(created.id) }
            await #expect(throws: BelfryClientError.unauthorized(stepUp)) { try await stale.forget(created.id) }
            try await client.terminate(created.id)
        }
    }

    @Test func aServerWithoutAccountBindingIgnoresTokens() async throws {
        let issuer = FakeIssuer(clock: clock)
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            #expect(try await server.client(book).info().account == nil)
            let tokens = TokenSource(issuer: issuer)
            _ = try await server.client(book, token: tokens.provider).create(CreateTerminalRequest())
            _ = try await server.client(book).terminals()
        }
    }

    @Test func pairingNeedsTheOwnersToken() async throws {
        let issuer = FakeIssuer(clock: clock)
        let pairingTests = PairingEndToEndTests()
        let serverIdentity = try DeviceIdentity.ephemeral(name: "mini")
        let clientIdentity = try DeviceIdentity.ephemeral(name: "book")
        let devices = InMemoryPairedDeviceStore()
        let coordinator = PairingCoordinator(serverName: "mini", serverPin: serverIdentity.pin, devices: devices)
        let events = await coordinator.events()
        await coordinator.open()
        let running = try await PairingServer.start(
            try pairingTests.makeServer(identity: serverIdentity, devices: devices, tls: true, pairing: coordinator,
                                        account: issuer.boundBinding()))
        do {
            await #expect(throws: BelfryClientError.unauthorized(BelfryAuthChallenge(description: "sign in: this server needs its owner's token"))) {
                _ = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook")
            }
            let mallory = TokenSource(issuer: issuer, subject: "mallory")
            await #expect(throws: BelfryClientError.self) {
                _ = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook",
                                                  token: mallory.provider)
            }
            #expect(devices.all().isEmpty)

            let serverSide = pairingTests.answer(coordinator, events: events, accept: true)
            let pairing = try await BelfryPairing.start(baseURL: running.url, identity: clientIdentity, deviceName: "MacBook",
                                                        token: TokenSource(issuer: issuer).provider)
            _ = try await pairing.confirm()
            #expect(try await serverSide.value == pairing.code)
            #expect(devices.device(for: clientIdentity.pin)?.name == "MacBook")

            // The newly paired device needs both its key and the owner's token.
            let tokens = TokenSource(issuer: issuer)
            let client = BelfryClient(baseURL: running.url, serverPin: pairing.serverPin, identity: clientIdentity,
                                      token: tokens.provider)
            let created = try await client.create(CreateTerminalRequest(command: "echo"))
            #expect(created.creator == .device(name: "MacBook", keyHash: clientIdentity.pin.hex))
            let anonymous = BelfryClient(baseURL: running.url, serverPin: pairing.serverPin, identity: clientIdentity)
            await #expect(throws: BelfryClientError.unauthorized(BelfryAuthChallenge(description: "sign in: this server needs its owner's token"))) {
                _ = try await anonymous.terminals()
            }
            try await running.shutdown()
        } catch {
            try? await running.shutdown()
            throw error
        }
    }
}
