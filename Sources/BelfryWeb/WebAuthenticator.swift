// WebAuthenticator.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

public struct PasskeyCredential: Codable, Sendable, Equatable {
    /// Base64url credential id.
    public var id: String
    /// The public key as SPKI DER.
    public var publicKey: Data
    public var name: String
    public var createdAt: Date
    public var signCount: UInt32
    public var lastUsedAt: Date?
}

/// Who may use the web UI, and their signed-in browser sessions. Two layers:
/// 1. the tailnet identity Tailscale Serve puts in `Tailscale-User-Login` must be the owner's;
/// 2. the browser must hold a session from a passkey sign-in.
///
/// The first passkey needs the one-time setup code shown on the server Mac, so someone who only
/// reaches the port (another local user forging the header on 127.0.0.1, say) can't enroll one.
public actor WebAuthenticator {
    public struct Configuration: Sendable {
        /// The owner's tailnet login, e.g. `alice@github`. Nil turns the Tailscale check off,
        /// which `BelfryWebServer` allows only on a loopback listener.
        public var ownerLogin: String?
        public var relyingParty: WebAuthnRelyingParty
        public var serverName: String
        /// Nil keeps passkeys in memory (tests).
        public var credentialsFile: URL?
        public var sessionLifetime: Duration
        /// Names the app and CLI where the page says to find the setup code.
        public var variant: BelfryVariant
        /// The CLI that reaches this server: `belfry-beta`, or `belfry --instance alpha` (issue 0096).
        public var cli: String

        public init(ownerLogin: String?, relyingParty: WebAuthnRelyingParty, serverName: String,
                    credentialsFile: URL?, sessionLifetime: Duration = .seconds(12 * 3600), variant: BelfryVariant = .prod,
                    cli: String? = nil) {
            self.variant = variant
            self.cli = cli ?? variant.cliExecutableName
            self.ownerLogin = ownerLogin
            self.relyingParty = relyingParty
            self.serverName = serverName
            self.credentialsFile = credentialsFile
            self.sessionLifetime = sessionLifetime
        }
    }

    public enum Failure: Error, Equatable {
        case notSignedIn
        case badSetupCode
        case unknownChallenge
        case unknownCredential
        case verification(String)
        case storage(String)
    }

    public static let cookieName = "__Host-belfry"
    /// WebKit (Safari and WKWebView) refuses a `__Host-` cookie set over http://localhost but keeps
    /// a `Secure` one (issue 0036), so a plain-http loopback origin (`--local-only`) uses this name.
    public static let loopbackCookieName = "belfry"
    static let maxSetupAttempts = 5
    /// Ceremonies started and not finished; the oldest is dropped past this, so a caller can't
    /// grow the table by asking for options without ever answering.
    static let maxPendingChallenges = 32

    private struct Challenge {
        var bytes: Data
        var registration: Bool
        var expires: ContinuousClock.Instant
        var grant: Grant?
    }

    /// What let a registration in, rechecked before its passkey is stored (issue 0152).
    private enum Grant: Equatable {
        /// The setup code as it was when the registration started; any change to the code retires it.
        case setupCode(UUID)
        case session(String)
    }

    public let configuration: Configuration
    private var credentials: [PasskeyCredential]
    private var sessions: [String: ContinuousClock.Instant] = [:]
    private var challenges: [String: Challenge] = [:]
    private var sessionWatchers: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var setupCode: String?
    private var setupState = LocalWebSetupCode.State.available
    private var setupFailures = 0
    private var setupGrant = UUID()
    private let clock = ContinuousClock()
    private var logger: Logger { BelfryLogging.logger("WebAuth") }

    public init(configuration: Configuration) throws(Failure) {
        self.configuration = configuration
        self.credentials = try Self.load(configuration.credentialsFile)
        self.setupCode = Self.makeSetupCode()
    }

    /// The live sign-in sessions and the seconds each has left, for an exec hand-off (issue 0025).
    /// The tokens are secrets: they must only travel in the hand-off's unlinked file.
    public func exportSessions() -> [String: Double] {
        let now = clock.now
        var exported: [String: Double] = [:]
        for (token, expiry) in sessions where expiry > now {
            let left = now.duration(to: expiry).components
            exported[token] = Double(left.seconds) + Double(left.attoseconds) / 1e18
        }
        return exported
    }

    /// Takes the sessions of a previous image of this host, each capped at the session lifetime.
    public func importSessions(_ imported: [String: Double]) {
        let now = clock.now
        let lifetime = configuration.sessionLifetime
        for (token, seconds) in imported where seconds > 0 && !token.isEmpty {
            sessions[token] = now.advanced(by: min(.milliseconds(Int64(seconds * 1000)), lifetime))
        }
    }

    /// The code to show on the server Mac; nil once used or after too many wrong tries.
    public var currentSetupCode: String? { setupCode }

    /// The setup code for the local tier's admin route and the app's Status window (issue 0035).
    public func setupCodeStatus() -> LocalWebSetupCode {
        LocalWebSetupCode(state: setupState, code: setupCode, passkeys: credentials.count)
    }

    /// Replaces the setup code (used, locked or not) with a new one and clears the wrong tries.
    public func renewSetupCode() -> LocalWebSetupCode {
        setupCode = Self.makeSetupCode()
        setupState = .available
        setupFailures = 0
        retireSetupGrant()
        logger.notice("new setup code made")
        return setupCodeStatus()
    }

    /// What an exec hand-off carries so the next image keeps the same code (issue 0035).
    public struct SetupCodeHandoff: Codable, Sendable, Equatable {
        public var state: LocalWebSetupCode.State
        public var code: String?
        public var failures: Int
    }

    public func exportSetupCode() -> SetupCodeHandoff {
        SetupCodeHandoff(state: setupState, code: setupCode, failures: setupFailures)
    }

    public func importSetupCode(_ imported: SetupCodeHandoff) {
        guard imported.state != .available || imported.code.map({ Self.normalize($0).count == 8 }) == true else { return }
        setupState = imported.state
        setupCode = imported.state == .available ? imported.code : nil
        setupFailures = min(max(imported.failures, 0), Self.maxSetupAttempts)
        retireSetupGrant()
    }

    public func isOwner(tailscaleLogin: String?) -> Bool {
        guard let owner = configuration.ownerLogin else { return true }
        guard let login = tailscaleLogin else { return false }
        return login.caseInsensitiveCompare(owner) == .orderedSame
    }

    public func isSignedIn(cookieHeader: String?) -> Bool {
        guard let token = sessionToken(cookieHeader), let expiry = sessions[token] else { return false }
        if expiry < clock.now {
            endSession(token)
            return false
        }
        return true
    }

    public struct Status: Codable, Sendable {
        public var serverName: String
        public var owner: String?
        public var signedIn: Bool
        public var passkeyCount: Int
        public var setupAvailable: Bool
        /// Where the server Mac shows the setup code, e.g. "Belfry Beta app › Status".
        public var setupCodeApp: String
        /// The command that prints it, e.g. `belfry-beta web setup-code`.
        public var setupCodeCommand: String
    }

    /// Where to find the setup code, for messages.
    public static func setupCodeHint(_ variant: BelfryVariant, cli: String? = nil) -> String {
        "\(variant.displayName) app › Status on the server Mac, or run `\(setupCodeCommand(variant, cli: cli))` there"
    }

    public static func setupCodeCommand(_ variant: BelfryVariant, cli: String? = nil) -> String {
        "\(cli ?? variant.cliExecutableName) web setup-code"
    }

    /// Returns when the session in `cookieHeader` ends: signed out or expired, or at once if it
    /// isn't a live session. Live streams race this, so ending a session ends its streams.
    public func waitUntilSessionEnds(cookieHeader: String?) async {
        guard let token = sessionToken(cookieHeader), let expiry = sessions[token], expiry > clock.now else { return }
        let id = UUID()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [clock] in try? await clock.sleep(until: expiry) }
            group.addTask { await self.waitForSignOut(token, id: id) }
            await group.next()
            group.cancelAll()
        }
    }

    private func waitForSignOut(_ token: String, id: UUID) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard sessions[token] != nil, !Task.isCancelled else { return continuation.resume() }
                sessionWatchers[token, default: [:]][id] = continuation
            }
        } onCancel: {
            Task { await self.releaseWatcher(token, id: id) }
        }
    }

    private func releaseWatcher(_ token: String, id: UUID) {
        sessionWatchers[token]?.removeValue(forKey: id)?.resume()
        if sessionWatchers[token]?.isEmpty == true { sessionWatchers[token] = nil }
    }

    private func endSession(_ token: String) {
        sessions[token] = nil
        challenges = challenges.filter { $0.value.grant != .session(token) }
        for watcher in (sessionWatchers.removeValue(forKey: token) ?? [:]).values { watcher.resume() }
    }

    public func status(cookieHeader: String?) -> Status {
        Status(serverName: configuration.serverName, owner: configuration.ownerLogin,
               signedIn: isSignedIn(cookieHeader: cookieHeader), passkeyCount: credentials.count,
               setupAvailable: setupCode != nil, setupCodeApp: "\(configuration.variant.displayName) app › Status",
               setupCodeCommand: Self.setupCodeCommand(configuration.variant, cli: configuration.cli))
    }

    // MARK: - Registration

    public struct RegistrationOptions: Codable, Sendable {
        public var challengeId: String
        public var challenge: String
        public var rpId: String
        public var rpName: String
        public var userId: String
        public var userName: String
        public var excludeCredentials: [String]
    }

    /// A signed-in browser may add passkeys; otherwise the setup code is required.
    public func beginRegistration(cookieHeader: String?, setupCode code: String?) throws(Failure) -> RegistrationOptions {
        let grant: Grant
        if isSignedIn(cookieHeader: cookieHeader), let token = sessionToken(cookieHeader) {
            grant = .session(token)
        } else {
            guard let expected = setupCode, let code else { throw .badSetupCode }
            guard Self.normalize(code) == Self.normalize(expected) else {
                setupFailures += 1
                if setupFailures >= Self.maxSetupAttempts {
                    setupCode = nil
                    setupState = .locked
                    retireSetupGrant()
                    logger.notice("setup code disabled after \(Self.maxSetupAttempts) wrong tries; make a new one in Belfry.app's Status window or with `belfry web setup-code --new`")
                }
                throw .badSetupCode
            }
            grant = .setupCode(setupGrant)
        }
        let (id, bytes) = newChallenge(registration: true, grant: grant)
        let owner = configuration.ownerLogin ?? NSUserName()
        return RegistrationOptions(challengeId: id, challenge: Base64URL.encode(bytes), rpId: configuration.relyingParty.id,
                                   rpName: "Belfry on \(configuration.serverName)",
                                   userId: Base64URL.encode(Data(SHA256.hash(data: Data(owner.utf8))).prefix(16)),
                                   userName: owner, excludeCredentials: credentials.map(\.id))
    }

    public struct Registration: Codable, Sendable {
        public var challengeId: String
        public var credentialId: String
        public var clientDataJSON: String
        public var authenticatorData: String
        public var publicKey: String
        public var algorithm: Int
        public var name: String?
    }

    /// Stores the passkey and returns a new session token.
    public func finishRegistration(_ registration: Registration) throws(Failure) -> String {
        guard let challenge = takeChallenge(registration.challengeId, registration: true) else { throw .unknownChallenge }
        guard let credentialID = Base64URL.decode(registration.credentialId),
              let clientData = Base64URL.decode(registration.clientDataJSON),
              let authenticatorData = Base64URL.decode(registration.authenticatorData),
              let publicKey = Base64URL.decode(registration.publicKey) else { throw .verification("malformed") }
        let key: P256.Signing.PublicKey
        do {
            key = try configuration.relyingParty.verifyRegistration(
                clientDataJSON: clientData, authenticatorData: authenticatorData, publicKeyDER: publicKey,
                algorithm: registration.algorithm, credentialID: credentialID, challenge: challenge.bytes)
        } catch {
            throw .verification("\(error)")
        }
        guard !credentials.contains(where: { $0.id == Base64URL.encode(credentialID) }) else {
            throw .verification("credential already registered")
        }
        switch challenge.grant {
        case .setupCode(let grant):
            guard grant == setupGrant, setupCode != nil else { throw .badSetupCode }
        case .session(let token):
            guard let expiry = sessions[token], expiry > clock.now else { throw .notSignedIn }
        case nil:
            throw .unknownChallenge
        }
        let name = String((registration.name ?? "Passkey").prefix(64))
        let candidate = credentials + [PasskeyCredential(id: Base64URL.encode(credentialID), publicKey: key.derRepresentation,
                                                         name: name, createdAt: Date(), signCount: 0)]
        try save(candidate)
        credentials = candidate
        if case .setupCode = challenge.grant {
            setupCode = nil
            setupState = .used
            retireSetupGrant()
        }
        logger.notice("passkey added: \(name, privacy: .public)")
        return newSession()
    }

    // MARK: - Sign-in

    public struct SignInOptions: Codable, Sendable {
        public var challengeId: String
        public var challenge: String
        public var rpId: String
        public var allowCredentials: [String]
    }

    public func beginSignIn() -> SignInOptions {
        let (id, bytes) = newChallenge(registration: false, grant: nil)
        return SignInOptions(challengeId: id, challenge: Base64URL.encode(bytes), rpId: configuration.relyingParty.id,
                             allowCredentials: credentials.map(\.id))
    }

    public struct Assertion: Codable, Sendable {
        public var challengeId: String
        public var credentialId: String
        public var clientDataJSON: String
        public var authenticatorData: String
        public var signature: String
    }

    public func finishSignIn(_ assertion: Assertion) throws(Failure) -> String {
        guard let challenge = takeChallenge(assertion.challengeId, registration: false) else { throw .unknownChallenge }
        guard let index = credentials.firstIndex(where: { $0.id == assertion.credentialId }) else { throw .unknownCredential }
        guard let clientData = Base64URL.decode(assertion.clientDataJSON),
              let authenticatorData = Base64URL.decode(assertion.authenticatorData),
              let signature = Base64URL.decode(assertion.signature),
              let key = try? P256.Signing.PublicKey(derRepresentation: credentials[index].publicKey) else {
            throw .verification("malformed")
        }
        do {
            credentials[index].signCount = try configuration.relyingParty.verifyAssertion(
                clientDataJSON: clientData, authenticatorData: authenticatorData, signature: signature, publicKey: key,
                challenge: challenge.bytes, storedSignCount: credentials[index].signCount)
        } catch {
            throw .verification("\(error)")
        }
        credentials[index].lastUsedAt = Date()
        try? save(credentials)
        return newSession()
    }

    public func signOut(cookieHeader: String?) {
        if let token = sessionToken(cookieHeader) { endSession(token) }
    }

    public func sessionCookie(_ token: String) -> String {
        "\(sessionCookieName)=\(token); Path=/; Max-Age=\(Int(configuration.sessionLifetime.components.seconds)); HttpOnly; Secure; SameSite=Strict"
    }

    public nonisolated var clearedCookie: String {
        "\(sessionCookieName)=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Strict"
    }

    /// The session cookie's name for this server's origin: `__Host-belfry` everywhere except a
    /// plain-http loopback origin, where browsers drop `__Host-` cookies.
    public nonisolated var sessionCookieName: String { Self.sessionCookieName(origin: configuration.relyingParty.origin) }

    public static func sessionCookieName(origin: String) -> String {
        guard let url = URL(string: origin), url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              ["localhost", "127.0.0.1", "::1"].contains(host) else { return cookieName }
        return loopbackCookieName
    }

    // MARK: - Helpers

    private func newSession() -> String {
        let now = clock.now
        for (token, expiry) in sessions where expiry < now { endSession(token) }
        let token = Base64URL.encode(Self.random(32))
        sessions[token] = now.advanced(by: configuration.sessionLifetime)
        return token
    }

    private func newChallenge(registration: Bool, grant: Grant?) -> (String, Data) {
        let now = clock.now
        challenges = challenges.filter { $0.value.expires > now }
        while challenges.count >= Self.maxPendingChallenges,
              let oldest = challenges.min(by: { $0.value.expires < $1.value.expires })?.key {
            challenges[oldest] = nil
        }
        let id = Base64URL.encode(Self.random(16))
        let bytes = Self.random(32)
        challenges[id] = Challenge(bytes: bytes, registration: registration, expires: now.advanced(by: .seconds(300)),
                                   grant: grant)
        return (id, bytes)
    }

    /// Ends the current setup grant and every registration started under it.
    private func retireSetupGrant() {
        setupGrant = UUID()
        challenges = challenges.filter {
            guard case .setupCode = $0.value.grant else { return true }
            return false
        }
    }

    private func takeChallenge(_ id: String, registration: Bool) -> Challenge? {
        guard let challenge = challenges.removeValue(forKey: id), challenge.registration == registration,
              challenge.expires > clock.now else { return nil }
        return challenge
    }

    private func sessionToken(_ cookieHeader: String?) -> String? {
        guard let cookieHeader else { return nil }
        let cookieName = sessionCookieName
        for pair in cookieHeader.split(separator: ";") {
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if parts.count == 2, parts[0] == cookieName { return String(parts[1]) }
        }
        return nil
    }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    static func makeSetupCode() -> String {
        var generator = SystemRandomNumberGenerator()
        let digits = (0..<8).map { _ in String(Int.random(in: 0...9, using: &generator)) }.joined()
        return "\(digits.prefix(4))-\(digits.suffix(4))"
    }

    static func normalize(_ code: String) -> String {
        code.filter(\.isNumber)
    }

    private static func load(_ url: URL?) throws(Failure) -> [PasskeyCredential] {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try BelfryWebJSON.decoder().decodeUntrusted([PasskeyCredential].self, from: Data(contentsOf: url))
        } catch {
            throw .storage("can't read \(url.path): \(error)")
        }
    }

    /// Writes `list` in place of the stored passkeys; callers publish it only once this returns.
    /// With no `credentialsFile` the passkeys live in memory only, and there is nothing to write.
    private func save(_ list: [PasskeyCredential]) throws(Failure) {
        guard let url = configuration.credentialsFile else { return }
        do {
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try BelfryWebJSON.encoder().encode(list)
            let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).tmp")
            guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
            }
            // rename(2), not replaceItemAt: on Linux that needs `url` to exist, so the first
            // passkey could never be saved.
            guard rename(temporary.path, url.path) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(at: temporary)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        } catch {
            throw .storage("can't write \(url.path): \(error)")
        }
    }
}

enum BelfryWebJSON {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
