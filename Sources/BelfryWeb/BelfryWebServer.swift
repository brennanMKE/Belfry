// BelfryWebServer.swift

import BelfryProtocol
import BelfryServer
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import Router
import WebSockets
#if canImport(os)
import os
#endif

/// The browser UI: static pages, a JSON API and the binary terminal stream, on a cleartext
/// listener that only binds to loopback. Tailscale Serve terminates HTTPS in front of it and
/// adds the caller's tailnet identity; `WebAuthenticator` checks that identity and the passkey
/// session on every request.
public struct BelfryWebServer: Sendable {
    public struct Configuration: Sendable {
        public var port: UInt16
        public var host: String
        /// The browser is one creator (`.local("browser")`) with the per-creator limits.
        public var limits: TerminalLimits

        public init(host: String = "127.0.0.1", port: UInt16 = 0, limits: TerminalLimits = TerminalLimits()) {
            self.host = host
            self.port = port
            self.limits = limits
        }
    }

    public enum ConfigurationError: Error, CustomStringConvertible {
        case notLoopback(String)

        public var description: String {
            switch self {
            case .notLoopback(let host): "the web listener must bind to loopback, not \(host)"
            }
        }
    }

    public let configuration: Configuration
    public let provider: any PTYProvider
    public let authenticator: WebAuthenticator
    public let limiter: TerminalLimiter
    /// Registers the browser's streams, so a request (issue 0168) to a terminal the browser
    /// controls is answered `unsupported` rather than `noClient`.
    public let clientRequests: ClientRequests?
    private let assets: WebAssets
    private let origin: String

    public init(configuration: Configuration, provider: any PTYProvider, authenticator: WebAuthenticator,
                limiter: TerminalLimiter? = nil, clientRequests: ClientRequests? = nil) throws(ConfigurationError) {
        guard ["127.0.0.1", "::1", "localhost"].contains(configuration.host) else {
            throw .notLoopback(configuration.host)
        }
        self.configuration = configuration
        self.provider = provider
        self.authenticator = authenticator
        self.limiter = limiter ?? TerminalLimiter(limits: configuration.limits)
        self.clientRequests = clientRequests
        self.assets = WebAssets.load()
        self.origin = authenticator.configuration.relyingParty.origin
    }

    public func run(onListening: @escaping @Sendable ([String]) -> Void = { _ in },
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        // BSD sockets, not `TCPListener`: under load an `NWListener` sometimes stayed in setup for
        // over 30 s before it bound (issue 0070). The local tier binds the same way.
        let host = configuration.host == "localhost" ? "127.0.0.1" : configuration.host
        let listener = try BSDSocketListener(configuration: .init(host: host, port: configuration.port))
        let gate = WebGate(authenticator: authenticator, origin: origin)
        let stream = makeStream()
        let router = try makeRouter()
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            gate
            stream
            router
        }
        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { try await server.run() }
            group.addTask {
                let addresses = try await server.waitUntilRunning()
                onListening(addresses.map { "\($0)" })
            }
            group.addTask {
                await shutdown()
                server.requestShutdown()
            }
        }
    }

    // MARK: - Routes

    func makeRouter() throws -> Router {
        let provider = self.provider
        let auth = self.authenticator
        let assets = self.assets
        let limiter = self.limiter
        let client = ClientIdentity.local("browser")
        return try Router {
            GET("/") { _, _ in assets.response(for: "index.html") }
            GET("/assets/*path") { _, context in assets.response(for: context.params["path"] ?? "") }
            // Browsers ask for this on their own, before or without reading the page's icon links.
            GET("/favicon.ico") { _, _ in assets.response(for: "icons/favicon-32.png") }
            // Safari asks for these at the root for Favorites and bookmark tiles.
            GET("/apple-touch-icon.png") { _, _ in assets.response(for: "icons/apple-touch-icon.png") }
            GET("/apple-touch-icon-precomposed.png") { _, _ in assets.response(for: "icons/apple-touch-icon.png") }

            GET("/api/session") { request, _ in
                try Web.json(await auth.status(cookieHeader: Web.cookie(request)))
            }
            POST("/api/passkeys/register/options") { request, _ in
                struct Body: Decodable { var setupCode: String? }
                let body = try await Web.decode(Body.self, request) ?? Body()
                do {
                    return try Web.json(try await auth.beginRegistration(cookieHeader: Web.cookie(request), setupCode: body.setupCode))
                } catch {
                    return try Web.authFailure(error, variant: auth.configuration.variant, cli: auth.configuration.cli)
                }
            }
            POST("/api/passkeys/register") { request, _ in
                guard let body = try await Web.decode(WebAuthenticator.Registration.self, request) else { return try Web.badRequest() }
                do {
                    let token = try await auth.finishRegistration(body)
                    return Web.signedIn(await auth.sessionCookie(token))
                } catch {
                    return try Web.authFailure(error, variant: auth.configuration.variant, cli: auth.configuration.cli)
                }
            }
            POST("/api/passkeys/signin/options") { _, _ in
                try Web.json(await auth.beginSignIn())
            }
            POST("/api/passkeys/signin") { request, _ in
                guard let body = try await Web.decode(WebAuthenticator.Assertion.self, request) else { return try Web.badRequest() }
                do {
                    let token = try await auth.finishSignIn(body)
                    return Web.signedIn(await auth.sessionCookie(token))
                } catch {
                    return try Web.authFailure(error, variant: auth.configuration.variant, cli: auth.configuration.cli)
                }
            }
            POST("/api/signout") { request, _ in
                await auth.signOut(cookieHeader: Web.cookie(request))
                var headers = HTTPFields()
                headers.append(.setCookie, string: auth.clearedCookie)
                return HTTPResponse(status: .noContent, headers: headers)
            }

            GET("/api/terminals") { request, _ in
                guard await auth.isSignedIn(cookieHeader: Web.cookie(request)) else { return try Web.unauthorized() }
                return try Web.json(await provider.terminals())
            }
            POST("/api/terminals") { request, _ in
                guard await auth.isSignedIn(cookieHeader: Web.cookie(request)) else { return try Web.unauthorized() }
                guard var body = try await Web.decode(CreateTerminalRequest.self, request) else { return try Web.badRequest() }
                do {
                    try BelfryServer.validate(body, for: provider)
                    body.purpose = .interactive
                    let create = body
                    let created = try await limiter.create(.interactive, for: client, in: provider) {
                        try await provider.create(create, for: client)
                    }
                    return try Web.json(created.terminal, status: .created)
                } catch {
                    return try BelfryServer.failure(error)
                }
            }
            DELETE("/api/terminals/:id") { request, context in
                guard await auth.isSignedIn(cookieHeader: Web.cookie(request)) else { return try Web.unauthorized() }
                do {
                    try await provider.terminate(context.params["id"] ?? "", by: client)
                    return HTTPResponse(status: .noContent)
                } catch {
                    return try BelfryServer.failure(error)
                }
            }
            POST("/api/terminals/:id/forget") { request, context in
                guard await auth.isSignedIn(cookieHeader: Web.cookie(request)) else { return try Web.unauthorized() }
                do {
                    try await provider.forget(context.params["id"] ?? "", by: client)
                    return HTTPResponse(status: .noContent)
                } catch {
                    return try BelfryServer.failure(error)
                }
            }
        }
    }

    func makeStream() -> WebSocketUpgrade {
        let provider = self.provider
        let auth = self.authenticator
        let origin = self.origin
        let maxObservers = configuration.limits.maxObservers
        let clientRequests = self.clientRequests
        let client = ClientIdentity.local("browser")
        return WebSocketUpgrade(path: Web.streamPath, configuration: Web.streamConfiguration,
                                origin: { $0.origin == origin }) { socket, request in
            let cookie = request.headers.firstValueString(for: .cookie)
            guard await auth.isOwner(tailscaleLogin: Web.tailscaleLogin(request.headers)),
                  await auth.isSignedIn(cookieHeader: cookie) else {
                try await socket.close(code: .policyViolation, reason: "sign in first")
                return
            }
            // Signing out or the session expiring ends the stream, not just later requests.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await BelfryServer.serveStream(socket: socket, query: request.query, provider: provider, client: client,
                                                       maxObservers: maxObservers, clientRequests: clientRequests)
                }
                group.addTask {
                    await auth.waitUntilSessionEnds(cookieHeader: cookie)
                    if !Task.isCancelled { try? await socket.close(code: .policyViolation, reason: "signed out") }
                }
                _ = try await group.next()
                group.cancelAll()
            }
        }
    }
}

/// Runs before everything else: only the owner's tailnet identity gets anything, and a request
/// that changes state must come from our own origin.
struct WebGate: HTTPMiddleware {
    let authenticator: WebAuthenticator
    let origin: String

    func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext, next: Next) async throws -> HTTPResponse {
        guard await authenticator.isOwner(tailscaleLogin: Web.tailscaleLogin(request.headers)) else {
            return Web.secured(try Web.json(ErrorBody(error: "this Belfry only serves its owner's tailnet login", code: BelfryErrorCode.notPermitted), status: HTTPStatus(code: 403)))
        }
        // Refuse the stream before the upgrade, not after it.
        if request.string(of: request.path) == Web.streamPath,
           !(await authenticator.isSignedIn(cookieHeader: request.headers.firstValueString(for: .cookie))) {
            return Web.secured(try Web.unauthorized())
        }
        if request.method != .get, request.method != .head, request.headers.firstValueString(for: .origin) != origin {
            return Web.secured(try Web.json(ErrorBody(error: "cross-origin request refused", code: BelfryErrorCode.notPermitted), status: HTTPStatus(code: 403)))
        }
        return Web.secured(try await next.handle(request, context: context))
    }
}

enum Web {
    static let maxBody = 64 * 1024
    static let streamPath = "/api/stream"
    /// Client frames are keystrokes, pastes (the page sends them in 64 KiB pieces) and resizes.
    static let streamConfiguration = BelfryServer.streamConfiguration(maxMessageSize: 1 << 20)

    static func tailscaleLogin(_ headers: some HTTPFieldCollection) -> String? {
        headers.firstValue(named: "Tailscale-User-Login").map { headers.string(of: $0) }
    }

    static func cookie(_ request: HTTPRequest) -> String? {
        request.headers.firstValueString(for: .cookie)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ request: HTTPRequest) async throws -> T? {
        let body = try await request.body.collect(upTo: maxBody).makeData()
        guard !body.isEmpty else { return nil }
        return try? BelfryWebJSON.decoder().decodeUntrusted(type, from: body)
    }

    static func json(_ value: some Encodable, status: HTTPStatus = .ok) throws -> HTTPResponse {
        var headers = HTTPFields()
        headers.append(.contentType, "application/json")
        headers.append(.cacheControl, "no-store")
        return HTTPResponse(status: status, headers: headers, body: .bytes(ByteBuffer(try BelfryWebJSON.encoder().encode(value))))
    }

    static func signedIn(_ cookie: String) -> HTTPResponse {
        var headers = HTTPFields()
        headers.append(.setCookie, string: cookie)
        headers.append(.cacheControl, "no-store")
        return HTTPResponse(status: .noContent, headers: headers)
    }

    static func badRequest() throws -> HTTPResponse {
        try json(ErrorBody(error: "invalid request body", code: BelfryErrorCode.invalidRequest), status: .badRequest)
    }

    static func unauthorized() throws -> HTTPResponse {
        try json(ErrorBody(error: "sign in first", code: BelfryErrorCode.unauthorized), status: HTTPStatus(code: 401))
    }

    static func authFailure(_ error: any Error, variant: BelfryVariant, cli: String? = nil) throws -> HTTPResponse {
        let message = switch error as? WebAuthenticator.Failure {
        case .badSetupCode: "wrong setup code, or it was used up or locked: see \(WebAuthenticator.setupCodeHint(variant, cli: cli))"
        case .notSignedIn: "sign in first"
        case .unknownChallenge: "the request expired; try again"
        case .unknownCredential: "unknown passkey"
        case .verification: "passkey check failed"
        case .storage: "couldn't save the passkey"
        case nil: "\(error)"
        }
        BelfryLogging.logger("WebAuth").notice("auth refused: \(String(describing: error), privacy: .public)")
        return try json(ErrorBody(error: message, code: BelfryErrorCode.unauthorized), status: HTTPStatus(code: 401))
    }

    /// Headers on every response: pages only from us, never framed, nothing sniffed.
    static func secured(_ response: HTTPResponse) -> HTTPResponse {
        var response = response
        response.headers.append(.contentSecurityPolicy,
                                "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
        response.headers.append(.xContentTypeOptions, "nosniff")
        response.headers.append(.xFrameOptions, "DENY")
        Self.append(&response.headers, "referrer-policy", "no-referrer")
        Self.append(&response.headers, "strict-transport-security", "max-age=31536000")
        Self.append(&response.headers, "cross-origin-opener-policy", "same-origin")
        Self.append(&response.headers, "cross-origin-resource-policy", "same-origin")
        Self.append(&response.headers, "permissions-policy", "camera=(), microphone=(), geolocation=()")
        return response
    }

    static func append(_ headers: inout HTTPFields, _ name: String, _ value: String) {
        var name = name
        var value = value
        name.withUTF8 { nameBytes in value.withUTF8 { headers.append(name: nameBytes.span, value: $0.span) } }
    }
}
