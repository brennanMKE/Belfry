// AccountBinding.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import HTTPCore
#if canImport(os)
import os
#endif

public enum AccountError: Error, Sendable, Equatable {
    case missingToken
    case malformedToken
    case unsupportedAlgorithm(String)
    /// No key in the issuer's set matches the token's key id, even after a refetch.
    case unknownKey
    case badSignature
    /// The issuer's keys have never been fetched, so nothing can be verified.
    case issuerUnreachable
    case malformedKeySet
    case wrongIssuer
    case wrongAudience
    case expired
    case notYetValid
    /// The token is valid but its subject isn't the server's owner.
    case notOwner
    /// Account binding is on but no owner has signed in on the server yet.
    case noOwner
    /// The action needs a sign-in at most `maxAge` seconds old.
    case signInTooOld(maxAge: Int)
    /// The owner couldn't be saved (or removed) in the `AccountStore`; nothing changed.
    case storeFailed(String)
}

/// The OpenID Connect issuer a server trusts for its owner's tokens. Belfry is provider-neutral:
/// any issuer that publishes a JWKS and signs with ES256 or RS256 works.
public struct OIDCConfiguration: Sendable, Equatable {
    /// Compared with the token's `iss` exactly.
    public var issuer: String
    /// The client id (or resource) tokens must name in `aud`.
    public var audience: String
    /// Nil discovers it from the issuer's `/.well-known/openid-configuration`.
    public var jwksURL: URL?
    public var algorithms: Set<JWTAlgorithm>
    /// Leeway for `exp`, `nbf`, `iat` and `auth_time` against this Mac's clock.
    public var clockSkew: TimeInterval
    /// How old a sign-in (`auth_time`) may be to create or control a terminal.
    public var recentSignIn: TimeInterval
    public var minimumRefetchInterval: TimeInterval
    public var keyRefreshInterval: TimeInterval

    public init(issuer: String, audience: String, jwksURL: URL? = nil, algorithms: Set<JWTAlgorithm> = [.es256, .rs256],
                clockSkew: TimeInterval = 60, recentSignIn: TimeInterval = 600,
                minimumRefetchInterval: TimeInterval = 60, keyRefreshInterval: TimeInterval = 3600) {
        self.issuer = issuer
        self.audience = audience
        self.jwksURL = jwksURL
        self.algorithms = algorithms
        self.clockSkew = clockSkew
        self.recentSignIn = recentSignIn
        self.minimumRefetchInterval = minimumRefetchInterval
        self.keyRefreshInterval = keyRefreshInterval
    }

    public var requirements: AccountRequirements {
        AccountRequirements(issuer: issuer, audience: audience, recentSignInSeconds: Int(recentSignIn))
    }
}

/// How fresh the caller's sign-in must be.
public enum AccountNeed: Sendable, Equatable {
    /// A valid token: listing, observing, the device's own info.
    case signedIn
    /// A valid token from a sign-in within `OIDCConfiguration.recentSignIn`: creating,
    /// controlling, ending or forgetting a terminal.
    case recentSignIn
}

/// Binds a server to its owner's account. The owner signs in once on the server Mac and the host
/// app passes that token to `bindOwner`, which records issuer and subject. From then on every
/// request but `GET /v1/info` needs, besides a paired device key, a bearer token signed by the
/// issuer for the configured audience whose subject is the owner (`verify`). Keys come from the
/// issuer's JWKS through a `JWKSCache`, so no request waits on the network once they are known.
public final class AccountBinding: Sendable {
    public let configuration: OIDCConfiguration
    public let store: any AccountStore
    let keys: JWKSCache
    private let now: @Sendable () -> Date

    /// `fetch` defaults to `OIDCDiscovery.fetcher` over HTTPS; tests pass an in-process issuer.
    public init(configuration: OIDCConfiguration, store: any AccountStore = InMemoryAccountStore(),
                fetch: JWKSCache.Fetch? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.store = store
        self.now = now
        let record = store.load()
        // Keys cached for another issuer are not this one's.
        let cached = record.owner?.issuer == configuration.issuer ? record.jwks : nil
        self.keys = JWKSCache(fetch: fetch ?? OIDCDiscovery.fetcher(issuer: configuration.issuer, jwksURL: configuration.jwksURL),
                              now: now, minimumRefetchInterval: configuration.minimumRefetchInterval,
                              refreshInterval: configuration.keyRefreshInterval, cached: cached,
                              onFetch: { data in
                                  do {
                                      try store.update { $0.jwks = data }
                                  } catch {
                                      Self.logger.error("Couldn't cache the issuer's keys: \(String(describing: error), privacy: .public)")
                                  }
                              })
    }

    public var owner: AccountOwner? {
        guard let owner = store.load().owner, owner.issuer == configuration.issuer else { return nil }
        return owner
    }

    /// Verifies the owner's token from a sign-in on the server Mac and records its issuer and
    /// subject as the owner, replacing any earlier one. The sign-in must be recent.
    @discardableResult
    public func bindOwner(token: String) async throws(AccountError) -> AccountOwner {
        let verified = try await verifySignedClaims(token)
        try checkRecent(verified)
        guard let subject = verified.subject, !subject.isEmpty else { throw .malformedToken }
        let owner = AccountOwner(issuer: configuration.issuer, subject: subject)
        try save { $0.owner = owner }
        Self.logger.info("Account owner bound")
        return owner
    }

    public func unbindOwner() throws(AccountError) {
        try save { $0.owner = nil }
    }

    private func save(_ change: (inout AccountRecord) -> Void) throws(AccountError) {
        do {
            try store.update(change)
        } catch {
            throw .storeFailed("\(error)")
        }
    }

    /// Checks a bearer token against the owner. Returns its claims.
    @discardableResult
    public func verify(_ token: String?, need: AccountNeed) async throws(AccountError) -> JWT.Claims {
        guard let token, !token.isEmpty else { throw .missingToken }
        guard let owner else { throw .noOwner }
        let claims = try await verifySignedClaims(token)
        guard claims.subject == owner.subject else { throw .notOwner }
        if need == .recentSignIn { try checkRecent(claims) }
        return claims
    }

    /// Signature, issuer, audience and validity times; not the subject.
    func verifySignedClaims(_ compact: String) async throws(AccountError) -> JWT.Claims {
        let token = try JWT(compact: compact)
        guard let algorithm = JWTAlgorithm(rawValue: token.header.algorithm),
              configuration.algorithms.contains(algorithm) else {
            throw .unsupportedAlgorithm(token.header.algorithm)
        }
        let candidates = try await keys.keys(for: algorithm, keyID: token.header.keyID)
        guard candidates.contains(where: { $0.verifies(token) }) else { throw .badSignature }
        let claims = token.claims
        guard claims.issuer == configuration.issuer else { throw .wrongIssuer }
        guard claims.audience.contains(configuration.audience) else { throw .wrongAudience }
        if claims.audience.count > 1, let party = claims.authorizedParty, party != configuration.audience {
            throw .wrongAudience
        }
        let current = now(), skew = configuration.clockSkew
        guard let expiresAt = claims.expiresAt else { throw .malformedToken }
        guard current < expiresAt.addingTimeInterval(skew) else { throw .expired }
        if let notBefore = claims.notBefore, current < notBefore.addingTimeInterval(-skew) { throw .notYetValid }
        if let issuedAt = claims.issuedAt, issuedAt.addingTimeInterval(-skew) > current { throw .notYetValid }
        return claims
    }

    private func checkRecent(_ claims: JWT.Claims) throws(AccountError) {
        let maxAge = Int(configuration.recentSignIn)
        guard let authTime = claims.authTime,
              now().timeIntervalSince(authTime) <= configuration.recentSignIn + configuration.clockSkew else {
            throw .signInTooOld(maxAge: maxAge)
        }
    }

    private static var logger: Logger { BelfryLogging.logger("AccountBinding") }
}

extension AccountError {
    var message: String {
        switch self {
        case .missingToken: "sign in: this server needs its owner's token"
        case .malformedToken: "the token is malformed"
        case .unsupportedAlgorithm(let algorithm): "tokens signed with \(algorithm) are not accepted"
        case .unknownKey: "the token's signing key is unknown"
        case .badSignature: "the token's signature is invalid"
        case .issuerUnreachable: "can't verify the token: the issuer's keys are unavailable"
        case .malformedKeySet: "the issuer's key set is malformed"
        case .wrongIssuer: "the token is from another issuer"
        case .wrongAudience: "the token is for another audience"
        case .expired: "the token has expired"
        case .notYetValid: "the token is not valid yet"
        case .notOwner: "the token is not the server owner's"
        case .noOwner: "not permitted: the server's owner hasn't signed in on it"
        case .signInTooOld: "this needs a recent sign-in"
        case .storeFailed: "the server couldn't save its account record"
        }
    }

    /// The body's `BelfryErrorCode`.
    var code: String {
        switch response.status {
        case 401: BelfryErrorCode.unauthorized
        case 409: BelfryErrorCode.notPermitted
        case 503: BelfryErrorCode.unavailable
        default: BelfryErrorCode.internal
        }
    }

    /// The status and, for a 401, the challenge. Never 403 (see `BelfryServer.failure`).
    var response: (status: Int, challenge: BelfryAuthChallenge?) {
        switch self {
        case .missingToken:
            (401, BelfryAuthChallenge(description: message))
        case .signInTooOld(let maxAge):
            (401, BelfryAuthChallenge(error: .insufficientUserAuthentication, description: message, maxAge: maxAge))
        case .issuerUnreachable, .malformedKeySet:
            (503, nil)
        case .noOwner:
            (409, nil)
        case .storeFailed:
            (500, nil)
        case .malformedToken, .unsupportedAlgorithm, .unknownKey, .badSignature, .wrongIssuer, .wrongAudience,
             .expired, .notYetValid, .notOwner:
            (401, BelfryAuthChallenge(error: .invalidToken, description: message))
        }
    }
}

/// Runs before the stream upgrade and the routes: every request but `GET /v1/info` needs the
/// owner's bearer token, and creating, controlling, changing, ending or forgetting a terminal, or
/// changing a Project's run, a recent sign-in. The device key is checked after this, by the routes
/// (`Caller`).
struct AccountGate: HTTPMiddleware {
    let account: AccountBinding

    func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext, next: Next) async throws -> HTTPResponse {
        let path = request.string(of: request.path)
        guard let need = Self.need(method: request.method, path: path, query: request.string(of: request.query)) else {
            return try await next.handle(request, context: context)
        }
        do throws(AccountError) {
            try await account.verify(Self.bearerToken(request.headers.firstValueString(for: .authorization)), need: need)
        } catch {
            return try Self.refusal(error)
        }
        return try await next.handle(request, context: context)
    }

    /// What a request needs; nil for the one route anyone paired may call.
    static func need(method: HTTPMethod, path: String, query: String) -> AccountNeed? {
        if path == BelfryPaths.info { return nil }
        // PIN pairing proves presence at the server; a client can't hold the owner's token for a
        // server it hasn't paired with, and a newly paired key still needs the token for the rest.
        if path == BelfryPaths.pairingPIN || path.hasPrefix(BelfryPaths.pairingPIN + "/") { return nil }
        if path == BelfryPaths.stream {
            return BelfryServer.queryItems(query)["role"] == TerminalRole.controller.rawValue ? .recentSignIn : .signedIn
        }
        if readOnlyPOSTs.contains(path) { return .signedIn }
        if path == BelfryPaths.terminals || path.hasPrefix(BelfryPaths.terminals + "/")
            || path.hasPrefix(projectsPrefix) {
            switch method {
            case .post, .delete, .patch, .put: return .recentSignIn
            default: return .signedIn
            }
        }
        return .signedIn
    }

    /// POSTs that only read, so a request body can carry their arguments (issue 0206).
    static let readOnlyPOSTs: Set<String> = [BelfryPaths.terminalStatus]

    private static let projectsPrefix = "/v1/projects/"

    static func bearerToken(_ header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    static func refusal(_ error: AccountError) throws -> HTTPResponse {
        let (status, challenge) = error.response
        BelfryServer.logger.notice("\(LogText.refused(status, "account: " + error.message), privacy: .public)")
        var response = try BelfryServer.json(ErrorBody(error: error.message, code: error.code),
                                                 status: HTTPStatus(code: status))
        if let challenge { response.headers.append(.wwwAuthenticate, string: challenge.headerValue) }
        return response
    }
}
