// JWKSCache.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

/// An issuer's signing keys, fetched once and then served from memory, so verifying a token
/// needs no network. A token naming a key the cache doesn't have triggers a refetch (the issuer
/// rotated its keys), and the set is refreshed when older than `refreshInterval`; either way at
/// most one fetch per `minimumRefetchInterval`, so forged key ids can't hammer the issuer. A
/// failed fetch keeps the keys already held: while the issuer is unreachable, tokens signed with
/// known keys keep verifying until they expire.
public actor JWKSCache {
    public typealias Fetch = @Sendable () async throws -> Data

    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private let minimumRefetchInterval: TimeInterval
    private let refreshInterval: TimeInterval
    private let onFetch: (@Sendable (Data) -> Void)?
    private var keys: [JWK]
    private var fetchedAt: Date?
    private var lastAttempt: Date?
    private var inFlight: Task<Void, Never>?
    /// Fetches attempted, for tests.
    private(set) var fetchCount = 0

    /// `cached` is a JWKS document kept from an earlier run; it is used until a fetch succeeds.
    /// `onFetch` gets every document fetched, to keep for the next run.
    public init(fetch: @escaping Fetch, now: @escaping @Sendable () -> Date = { Date() },
                minimumRefetchInterval: TimeInterval = 60, refreshInterval: TimeInterval = 3600,
                cached: Data? = nil, onFetch: (@Sendable (Data) -> Void)? = nil) {
        self.fetch = fetch
        self.now = now
        self.minimumRefetchInterval = minimumRefetchInterval
        self.refreshInterval = refreshInterval
        self.onFetch = onFetch
        self.keys = cached.flatMap { try? JWK.set(from: $0) } ?? []
    }

    /// The keys that may have signed a token with this algorithm and key id. Throws
    /// `issuerUnreachable` when no keys could ever be fetched, `unknownKey` when none match.
    public func keys(for algorithm: JWTAlgorithm, keyID: String?) async throws(AccountError) -> [JWK] {
        if keys.isEmpty || fetchedAt.map({ now().timeIntervalSince($0) >= refreshInterval }) ?? true {
            await refresh()
        }
        var matching = keys.filter { $0.matches(algorithm: algorithm, keyID: keyID) }
        if matching.isEmpty, keyID != nil {
            await refresh()
            matching = keys.filter { $0.matches(algorithm: algorithm, keyID: keyID) }
        }
        guard !matching.isEmpty else { throw keys.isEmpty ? .issuerUnreachable : .unknownKey }
        return matching
    }

    private func refresh() async {
        if let inFlight {
            await inFlight.value
            return
        }
        let current = now()
        if let lastAttempt, current.timeIntervalSince(lastAttempt) < minimumRefetchInterval { return }
        lastAttempt = current
        fetchCount += 1
        let task = Task { await self.fetchKeys(at: current) }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private func fetchKeys(at time: Date) async {
        do {
            let data = try await fetch()
            keys = try JWK.set(from: data)
            fetchedAt = time
            onFetch?(data)
        } catch {
            Self.logger.error("Couldn't fetch the issuer's keys: \(String(describing: error), privacy: .public)")
        }
    }

    private static var logger: Logger { BelfryLogging.logger("JWKS") }
}

/// Fetches an issuer's JWKS over HTTPS: from `jwksURL`, or else the `jwks_uri` of the issuer's
/// OpenID Connect discovery document, whose `issuer` must be `issuer` exactly.
public enum OIDCDiscovery {
    public enum Error: Swift.Error, Equatable {
        case notHTTPS(String)
        case status(Int)
        case invalidDocument
        case issuerMismatch(String)
        /// Off Apple platforms: account binding isn't served there yet (issue 0103), and leaving
        /// URLSession out keeps libcurl out of belfry-host.
        case unsupported
    }

    #if !canImport(Darwin)
    public static func fetcher(issuer: String, jwksURL: URL? = nil) -> JWKSCache.Fetch {
        { @Sendable in throw Error.unsupported }
    }
    #else
    public static func fetcher(issuer: String, jwksURL: URL? = nil, session: URLSession = .shared) -> JWKSCache.Fetch {
        { @Sendable in
            let keysURL: URL
            if let jwksURL {
                keysURL = jwksURL
            } else {
                let base = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
                guard let url = URL(string: base + "/.well-known/openid-configuration") else { throw Error.invalidDocument }
                let document = try await get(url, session: session)
                guard let object = try? JSONSerialization.jsonObject(with: document) as? [String: Any],
                      let uri = object["jwks_uri"] as? String, let url = URL(string: uri) else {
                    throw Error.invalidDocument
                }
                guard object["issuer"] as? String == issuer else {
                    throw Error.issuerMismatch(object["issuer"] as? String ?? "")
                }
                keysURL = url
            }
            return try await get(keysURL, session: session)
        }
    }

    private static func get(_ url: URL, session: URLSession) async throws -> Data {
        guard url.scheme == "https" else { throw Error.notHTTPS(url.absoluteString) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Error.status(status) }
        return data
    }
    #endif
}
