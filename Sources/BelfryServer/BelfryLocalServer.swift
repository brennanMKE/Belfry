// BelfryLocalServer.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
#if canImport(os)
import os
#endif
import Router
import WebSockets

/// The local tier: Belfry's API for same-user clients on this Mac (Batty, kolo, the `belfry`
/// CLI), on a Unix socket. The socket's folder must be owned by the server's user with mode
/// 0700, and every request and stream upgrade is refused unless the peer's uid (from the kernel)
/// is the server's. Callers name themselves in `Belfry-Client` and pass a per-process secret in
/// `Belfry-Secret`; `LocalTier` applies the rules. Serves the `BelfryLocalPaths` routes, the
/// terminal list, output, create, end and forget routes, `GET /v1/info` and `/v1/stream`. Never logs
/// argv, env, secrets or terminal input and output.
public struct BelfryLocalServer: Sendable {
    public struct Configuration: Sendable {
        /// The socket's path; its folder is created (0700) when missing and checked otherwise.
        public var socketPath: String
        public var info: ServerInfo
        public var streamKeepalive: WebSocketConfiguration.Keepalive?
        /// Applied per `Belfry-Client` name.
        public var limits: TerminalLimits
        /// Answers `GET /v1/local/status`; nil answers 404.
        public var status: (@Sendable () async -> BelfryStatusReport)?
        /// Answers the admin route `BelfryLocalAdmin.handoff` (issue 0025); nil answers 409.
        public var handoff: (@Sendable (LocalHandoffRequest) async throws -> LocalHandoffResponse)?
        /// Answers the admin routes `BelfryLocalAdmin.webSetupCode` (false) and `webSetupCodeNew`
        /// (true, a new code) (issue 0035); nil answers 409.
        public var webSetupCode: (@Sendable (_ renew: Bool) async -> LocalWebSetupCode)?
        /// Keeps limits changed through `BelfryLocalAdmin.limits` (issue 0171) before they apply;
        /// nil changes them for this run only.
        public var saveLimits: (@Sendable (TerminalLimits) throws -> Void)?
        /// Nil where permission prompts can't be reported (Linux).
        public var promptWatch: PromptWatch?
        public var savePromptAlerts: (@Sendable (Bool) throws -> Void)?

        public init(socketPath: String, info: ServerInfo,
                    streamKeepalive: WebSocketConfiguration.Keepalive? = BelfryServer.defaultStreamKeepalive,
                    limits: TerminalLimits = TerminalLimits(), status: (@Sendable () async -> BelfryStatusReport)? = nil,
                    handoff: (@Sendable (LocalHandoffRequest) async throws -> LocalHandoffResponse)? = nil,
                    webSetupCode: (@Sendable (_ renew: Bool) async -> LocalWebSetupCode)? = nil,
                    saveLimits: (@Sendable (TerminalLimits) throws -> Void)? = nil,
                    promptWatch: PromptWatch? = nil, savePromptAlerts: (@Sendable (Bool) throws -> Void)? = nil) {
            self.promptWatch = promptWatch
            self.savePromptAlerts = savePromptAlerts
            self.webSetupCode = webSetupCode
            self.saveLimits = saveLimits
            self.socketPath = socketPath
            self.info = info
            self.streamKeepalive = streamKeepalive
            self.limits = limits
            self.status = status
            self.handoff = handoff
        }
    }

    public let configuration: Configuration
    public let tier: LocalTier
    /// The paired-device API whose pairing window and devices the admin routes
    /// (`BelfryLocalAdmin`) manage; nil answers them 409.
    public let api: BelfryServer?
    /// The only uid let in: the server's own. Settable only from tests.
    let allowedUID: uid_t
    let agentCreated = AgentCreatedTerminals()

    /// `limiter` defaults to a new one for `configuration.limits`.
    /// `clientRequests` defaults to `api`'s, so `open` reaches controllers on either server.
    /// `documents` serves the document routes (issue 0182); pass the store the device API's
    /// `DocumentsDataService` uses, so both see the same documents in the same order.
    public init(configuration: Configuration, provider: any PTYProvider, limiter: TerminalLimiter? = nil,
                api: BelfryServer? = nil, clientRequests: ClientRequests? = nil, documents: DocumentStore? = nil,
                runs: RunStore? = nil) {
        self.init(configuration: configuration, provider: provider, allowedUID: getuid(), limiter: limiter, api: api,
                  clientRequests: clientRequests, documents: documents, runs: runs)
    }

    init(configuration: Configuration, provider: any PTYProvider, allowedUID: uid_t, limiter: TerminalLimiter? = nil,
         api: BelfryServer? = nil, clientRequests: ClientRequests? = nil, documents: DocumentStore? = nil,
         runs: RunStore? = nil) {
        self.configuration = configuration
        self.tier = LocalTier(provider: provider, limiter: limiter ?? TerminalLimiter(limits: configuration.limits),
                              clientRequests: clientRequests ?? api?.clientRequests ?? ClientRequests(), documents: documents,
                              runs: runs ?? api?.runs)
        self.api = api
        self.allowedUID = allowedUID
    }

    /// Bodies other than a local create.
    static let maxBodyBytes = 64 * 1024
    private static var logger: Logger { BelfryLogging.logger("LocalServer") }

    /// Runs until `shutdown` resolves, then drains and removes the socket. `onListening` gets the
    /// socket's path. Throws `BelfryLocalServerError` when the folder is unsafe or the path holds
    /// anything but a stale socket.
    public func run(onListening: @escaping @Sendable (String) -> Void = { _ in },
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        let path = configuration.socketPath
        try Self.prepareFolder((path as NSString).deletingLastPathComponent)
        let router = try makeRouter()
        let stream = makeStreamUpgrade()
        let gate = LocalPeerGate(allowedUID: allowedUID)
        let listener = try UnixSocketListener(path: path)
        do {
            try await listener.listen()
        } catch TransportError.failed(code: EADDRINUSE) {
            throw BelfryLocalServerError.socketInUse(path)
        }
        let server = Server(listeners: [listener],
                            protocols: [HTTP1(configuration: HTTP1Configuration(maxBodySize: LocalCreateRequest.maxBodyBytes))]) {
            gate
            stream
            router
        }
        do {
            try await withThrowingDiscardingTaskGroup { group in
                group.addTask { try await server.run() }
                group.addTask {
                    _ = try await server.waitUntilRunning()
                    Self.logger.notice("local tier listening")
                    onListening(path)
                }
                group.addTask {
                    await shutdown()
                    server.requestShutdown()
                }
            }
        } catch {
            await listener.close()
            throw error
        }
        await listener.close()
    }

    /// Creates `folder` with mode 0700 when it is missing, then checks it is a real folder (not a
    /// link) owned by this user with mode 0700, so no other user can reach or replace the socket.
    public static func prepareFolder(_ folder: String) throws(BelfryLocalServerError) {
        if mkdir(folder, 0o700) != 0 && errno != EEXIST {
            throw .unsafeFolder(folder, "can't create it: \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard lstat(folder, &info) == 0 else { throw .unsafeFolder(folder, String(cString: strerror(errno))) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw .unsafeFolder(folder, "not a folder") }
        guard info.st_uid == getuid() else { throw .unsafeFolder(folder, "owned by another user") }
        guard info.st_mode & 0o777 == 0o700 else {
            throw .unsafeFolder(folder, "mode is \(String(info.st_mode & 0o777, radix: 8)), not 700")
        }
    }

    /// Whether a connection's peer may use the local tier: the kernel's credentials, with the
    /// server's uid. Nil credentials (not a Unix socket) are refused.
    static func admits(_ credentials: PeerCredentials?, allowedUID: uid_t) -> Bool {
        credentials?.uid == allowedUID
    }

    // MARK: - Routes

    func makeRouter() throws -> Router {
        let tier = self.tier
        let info = {
            var info = configuration.info
            let features = BelfryServer.features(of: tier.provider)
            if !features.isEmpty { info.capabilities = features + (info.capabilities ?? []) }
            if info.instanceID != nil { info.capabilities = (info.capabilities ?? []) + [ServerCapability.serverInstanceID] }
            if info.instance != nil { info.capabilities = (info.capabilities ?? []) + [ServerCapability.serverInstance] }
            if let documents = tier.documents {
                info.capabilities = (info.capabilities ?? []) + [ServerCapability.documents]
                info.documentLimits = documents.limits
            }
            if tier.runs != nil {
                info.capabilities = (info.capabilities ?? []) + [ServerCapability.projectsRuns, ServerCapability.projectsRunsAdoptOnly,
                                                                 ServerCapability.projectsRunsStartOnce, ServerCapability.projectsRunsEndNamesRun,
                                                                 ServerCapability.projectsRunsRestartOnce, ServerCapability.projectsRunsRestartReplaces,
                                                                 ServerCapability.projectsRunsRestartSize, ServerCapability.projectsRunsStartSkipsEnding]
            }
            if tier.provider is any LocalPTYProvider {
                info.capabilities = (info.capabilities ?? []) + [ServerCapability.localCreateAsParent]
            }
            info.outputKeptBytes = info.outputKeptBytes ?? tier.provider.outputKeptBytes
            return info
        }()
        let status = configuration.status
        let handoff = configuration.handoff
        let webSetupCode = configuration.webSetupCode
        let saveLimits = configuration.saveLimits
        let promptWatch = configuration.promptWatch
        let savePromptAlerts = configuration.savePromptAlerts
        let limiter = tier.limiter
        let api = self.api
        let provider = tier.provider
        let agentCreated = self.agentCreated
        @Sendable func checkAdmin(_ request: HTTPRequest, _ context: RouteContext) async throws {
            try await LocalAdmin.check(client: request.headers.firstValue(named: "Belfry-Client").map { request.headers.string(of: $0) },
                                       secret: Self.secret(request), peerPID: context.connection.peerCredentials?.pid,
                                       provider: provider, agentCreated: agentCreated)
        }
        @Sendable func runRoute(_ request: HTTPRequest, _ context: RouteContext,
                                _ body: (RunStore, RunCaller, String) async throws -> HTTPResponse) async throws -> HTTPResponse {
            try await Self.respond {
                guard let runs = tier.runs else { return try BelfryServer.json(ErrorBody(error: "no such route"), status: .notFound) }
                return try await body(runs, .local(try Self.client(request)), context.params["projectId"] ?? "")
            }
        }
        @Sendable func admin(_ request: HTTPRequest, _ context: RouteContext) async throws -> PairingCoordinator {
            try await checkAdmin(request, context)
            return try LocalAdmin.pairing(api)
        }
        return try Router {
            GET(BelfryLocalAdmin.webSetupCode) { request, context in
                try await Self.respond {
                    try await checkAdmin(request, context)
                    guard let webSetupCode else { throw PTYProviderError.conflict("this server has no web UI") }
                    return try BelfryServer.json(await webSetupCode(false))
                }
            }
            POST(BelfryLocalAdmin.webSetupCodeNew) { request, context in
                try await Self.respond {
                    try await checkAdmin(request, context)
                    guard let webSetupCode else { throw PTYProviderError.conflict("this server has no web UI") }
                    return try BelfryServer.json(await webSetupCode(true))
                }
            }
            POST(BelfryLocalAdmin.handoff) { request, context in
                try await Self.respond {
                    try await checkAdmin(request, context)
                    guard let handoff else { throw PTYProviderError.conflict("this server can't hand off") }
                    let body: LocalHandoffRequest = try await Self.body(request)
                    return try BelfryServer.json(try await handoff(body), status: HTTPStatus(code: 202))
                }
            }
            GET(BelfryLocalAdmin.pairing) { request, context in
                try await Self.respond {
                    let pairing = try await admin(request, context)
                    let query = BelfryServer.queryItems(request.string(of: request.query))
                    guard query["wait"] == "1" else { return try BelfryServer.json(await LocalAdmin.state(pairing)) }
                    let known = Set((query["known"] ?? "").split(separator: ",").map(String.init))
                    return try BelfryServer.json(await LocalAdmin.wait(pairing, known: known))
                }
            }
            POST(BelfryLocalAdmin.pairingOpen) { request, context in
                try await Self.respond {
                    let pairing = try await admin(request, context)
                    let body: LocalPairingOpenRequest = try await Self.body(request)
                    if let seconds = body.seconds, !BelfryLocalAdmin.windowSeconds.contains(seconds) {
                        throw PTYProviderError.invalidRequest("a pairing window is \(BelfryLocalAdmin.windowSeconds.lowerBound) to \(BelfryLocalAdmin.windowSeconds.upperBound) seconds")
                    }
                    await pairing.open(for: body.seconds.map { .seconds($0) })
                    return try BelfryServer.json(await LocalAdmin.state(pairing))
                }
            }
            POST(BelfryLocalAdmin.pairingClose) { request, context in
                try await Self.respond {
                    try await admin(request, context).close()
                    return HTTPResponse(status: .noContent)
                }
            }
            GET(BelfryLocalAdmin.limits) { _, _ in
                try BelfryServer.json(LocalAdmin.limits(limiter.limits))
            }
            PUT(BelfryLocalAdmin.limits) { request, context in
                try await Self.respond {
                    try await checkAdmin(request, context)
                    let body: LocalTerminalLimitsRequest = try await Self.body(request)
                    guard let value = body.activePerCreator else { return try BelfryServer.json(LocalAdmin.limits(limiter.limits)) }
                    let before = limiter.limits.activePerCreator
                    let limits = try limiter.setActivePerCreator(value) { try saveLimits?($0) }
                    if before != value {
                        Self.logger.notice("running terminals per creator \(before, privacy: .public) -> \(value, privacy: .public)")
                    }
                    return try BelfryServer.json(LocalAdmin.limits(limits))
                }
            }
            GET(BelfryLocalAdmin.prompts) { _, _ in
                try await Self.respond {
                    guard let promptWatch else { throw PTYProviderError.conflict("this server can't report permission prompts") }
                    return try BelfryServer.json(await promptWatch.setting)
                }
            }
            PUT(BelfryLocalAdmin.prompts) { request, context in
                try await Self.respond {
                    try await checkAdmin(request, context)
                    guard let promptWatch else { throw PTYProviderError.conflict("this server can't report permission prompts") }
                    let body: LocalPromptAlertsRequest = try await Self.body(request)
                    try savePromptAlerts?(body.enabled)
                    await promptWatch.setEnabled(body.enabled)
                    Self.logger.notice("permission prompt alerts \(body.enabled ? "on" : "off", privacy: .public)")
                    return try BelfryServer.json(await promptWatch.setting)
                }
            }
            GET(BelfryLocalAdmin.devices) { _, _ in
                try BelfryServer.json(LocalAdmin.devices(api))
            }
            PUT("\(BelfryLocalAdmin.devices)/:hash/permissions") { request, context in
                try await Self.respond {
                    _ = try await admin(request, context)
                    let hash = context.params["hash"] ?? ""
                    let body: LocalDevicePermissionsRequest = try await Self.body(request)
                    guard let device = try LocalAdmin.setPermissions(api, keyHash: hash, body.permissions) else {
                        return try LocalAdmin.noDevice(hash)
                    }
                    return try BelfryServer.json(device)
                }
            }
            DELETE("\(BelfryLocalAdmin.devices)/:hash") { request, context in
                try await Self.respond {
                    _ = try await admin(request, context)
                    let hash = context.params["hash"] ?? ""
                    guard try LocalAdmin.unpair(api, keyHash: hash) else { return try LocalAdmin.noDevice(hash) }
                    return HTTPResponse(status: .noContent)
                }
            }
            GET(BelfryPaths.info) { _, _ in try BelfryServer.json(info) }
            GET(BelfryLocalPaths.serverStatus) { _, _ in
                guard let status else {
                    return try BelfryServer.json(ErrorBody(error: "this server keeps no status", code: BelfryErrorCode.notFound), status: .notFound)
                }
                return try BelfryServer.json(await status())
            }
            GET(BelfryPaths.terminals) { request, _ in
                let filter: TerminalFilter
                do throws(TerminalFilter.FilterError) {
                    filter = try BelfryServer.terminalFilter(request.string(of: request.query))
                } catch {
                    return try BelfryServer.json(ErrorBody(error: error.message, code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                return try BelfryServer.json(await tier.terminals(filter))
            }
            POST(BelfryPaths.terminals) { request, context in
                try await Self.respond {
                    let client = try Self.client(request)
                    let create: CreateTerminalRequest = try await Self.body(request)
                    let created = try await tier.create(create, for: client)
                    await agentCreated.record(created, by: context.connection.peerCredentials?.pid, provider: provider)
                    return try BelfryServer.json(created, status: .created)
                }
            }
            POST(BelfryPaths.terminalsBatch) { request, context in
                try await Self.respond {
                    let client = try Self.client(request)
                    let batch: BatchCreateTerminalsRequest = try await Self.body(request, limit: TerminalBatch.maxBodyBytes)
                    let response = try await tier.createBatch(batch, for: client)
                    for created in response.created {
                        await agentCreated.record(created, by: context.connection.peerCredentials?.pid, provider: provider)
                    }
                    return try BelfryServer.json(response, status: .created)
                }
            }
            DELETE("\(BelfryPaths.terminals)/:id") { request, context in
                try await Self.respond {
                    try await tier.terminate(try Self.id(context), by: try Self.client(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            POST("\(BelfryPaths.terminals)/:id/forget") { request, context in
                try await Self.respond {
                    try await tier.forget(try Self.id(context), by: try Self.client(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            GET("\(BelfryPaths.terminals)/:id") { _, context in
                try await Self.respond {
                    let id = try Self.id(context)
                    let answers = await TerminalStatusLookup.statuses([id], in: provider) { _ in true }
                    return try BelfryServer.json(answers.first ?? .unknown(id))
                }
            }
            POST(BelfryPaths.terminalStatus) { request, _ in
                try await Self.respond {
                    let query: TerminalStatusRequest = try await Self.body(request)
                    if let problem = TerminalStatusLookup.problem(with: query) { throw PTYProviderError.invalidRequest(problem) }
                    return try BelfryServer.json(TerminalStatusResponse(
                        terminals: await TerminalStatusLookup.statuses(query.ids, in: provider) { _ in true }))
                }
            }
            GET("\(BelfryPaths.terminals)/:id/output") { request, context in
                try await Self.respond {
                    let read = try TerminalOutputReader.request(fromQuery: request.string(of: request.query))
                    return try TerminalOutputReader.response(try await tier.output(try Self.id(context), read))
                }
            }
            GET("\(BelfryPaths.terminals)/:id/requests") { _, context in
                try await Self.respond { try BelfryServer.json(try await tier.requestState(try Self.id(context))) }
            }
            POST(BelfryLocalPaths.terminals) { request, context in
                try await Self.respond {
                    let client = try Self.client(request)
                    let create: LocalCreateRequest = try await Self.body(request, limit: LocalCreateRequest.maxBodyBytes)
                    var caller: ClientRequestCaller?
                    if create.asParent == true {
                        let pid = context.connection.peerCredentials?.pid
                        caller = ClientRequestCaller(pid: pid, startTime: pid.flatMap { tier.processFacts($0)?.startTime })
                    }
                    let created = try await tier.create(create, for: client, secret: Self.secret(request), caller: caller)
                    await agentCreated.record(created, by: context.connection.peerCredentials?.pid, provider: provider)
                    return try BelfryServer.json(created, status: .created)
                }
            }
            POST("\(BelfryLocalPaths.terminals)/:id/signal") { request, context in
                try await Self.respond {
                    let body: LocalSignalRequest = try await Self.body(request)
                    try await tier.signal(try Self.id(context), body.signal, by: try Self.client(request),
                                          secret: Self.secret(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            POST("\(BelfryLocalPaths.terminals)/:id/release") { request, context in
                try await Self.respond {
                    try await tier.releaseControl(try Self.id(context), by: try Self.client(request),
                                                  secret: Self.secret(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            PUT("\(BelfryLocalPaths.terminals)/:id/attention") { request, context in
                try await Self.respond {
                    let body: TerminalAttention = try await Self.body(request)
                    try await tier.setAttention(try Self.id(context), body, secret: Self.secret(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            POST("\(BelfryLocalPaths.terminals)/:id/open") { request, context in
                try await Self.respond {
                    let body: OpenLinkRequest = try await Self.body(request)
                    return try BelfryServer.json(try await tier.open(try Self.id(context), url: body.url, secret: Self.secret(request)))
                }
            }
            POST("\(BelfryLocalPaths.terminals)/:id/request") { request, context in
                let pid = context.connection.peerCredentials?.pid
                let caller = ClientRequestCaller(pid: pid, startTime: pid.flatMap { tier.processFacts($0)?.startTime })
                return try await Self.respond {
                    let body: ClientKindRequest = try await Self.envelope(request)
                    switch try await tier.beginRequest(try Self.id(context), body, secret: Self.secret(request), caller: caller) {
                    case .answered(let response):
                        var answered = try BelfryServer.json(response)
                        answered.headers.append(name: "Connection", value: "close")
                        return answered
                    case .sent(let call): return Self.awaiting(call)
                    }
                }
            }
            GET("\(BelfryLocalPaths.terminals)/:id/controller") { request, context in
                try await Self.respond {
                    try BelfryServer.json(try await tier.controller(try Self.id(context), secret: Self.secret(request)))
                }
            }
            PUT("\(BelfryLocalPaths.terminals)/:id/status") { request, context in
                try await Self.respond {
                    let body: LocalStatusRequest = try await Self.body(request)
                    try await tier.setStatus(try Self.id(context), body.status, secret: Self.secret(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            PATCH("\(BelfryLocalPaths.terminals)/:id/labels") { request, context in
                try await Self.respond {
                    let body: LocalLabelsRequest = try await Self.body(request)
                    let labels = try await tier.updateLabels(try Self.id(context), body, secret: Self.secret(request))
                    return try BelfryServer.json(LocalLabelsResponse(labels: labels))
                }
            }
            PATCH("\(BelfryLocalPaths.terminals)/:id/tags") { request, context in
                try await Self.respond {
                    let body: TerminalTagsRequest = try await Self.body(request)
                    let tags = try await tier.updateTags(try Self.id(context), body, by: try Self.client(request),
                                                         secret: Self.secret(request))
                    return try BelfryServer.json(TerminalTagsResponse(tags: tags))
                }
            }
            PATCH("\(BelfryLocalPaths.terminals)/:id/description") { request, context in
                try await Self.respond {
                    let body: TerminalDescriptionRequest = try await Self.body(request)
                    let description = try await tier.updateDescription(try Self.id(context), to: body.description,
                                                                       by: try Self.client(request), secret: Self.secret(request))
                    return try BelfryServer.json(TerminalDescriptionResponse(description: description))
                }
            }
            GET("\(BelfryLocalPaths.terminals)/:id/metadata") { request, context in
                try await Self.respond {
                    let metadata = try await tier.metadata(try Self.id(context), by: try Self.client(request))
                    return try BelfryServer.json(LocalMetadataRequest(metadata: metadata))
                }
            }
            PUT("\(BelfryLocalPaths.terminals)/:id/metadata") { request, context in
                try await Self.respond {
                    let body: LocalMetadataRequest = try await Self.body(request)
                    try await tier.setMetadata(try Self.id(context), body.metadata, by: try Self.client(request))
                    return HTTPResponse(status: .noContent)
                }
            }
            GET(BelfryLocalPaths.usage) { request, _ in
                try await Self.respond {
                    try BelfryServer.json(await tier.usage(for: try Self.client(request)))
                }
            }
            GET("\(BelfryLocalPaths.documents)/:collection") { _, context in
                try await Self.respond {
                    guard let store = tier.documents else { return try Self.noDocuments() }
                    return try BelfryServer.json(try await store.list(context.params["collection"] ?? ""))
                }
            }
            GET("\(BelfryLocalPaths.documents)/:collection/:id") { _, context in
                try await Self.respond {
                    guard let store = tier.documents else { return try Self.noDocuments() }
                    return try BelfryServer.json(try await store.get(context.params["collection"] ?? "", context.params["id"] ?? ""))
                }
            }
            PUT("\(BelfryLocalPaths.documents)/:collection/:id") { request, context in
                try await Self.respond {
                    guard let store = tier.documents else { return try Self.noDocuments() }
                    let client = try Self.client(request)
                    let body = try await Self.documentPut(request, limits: store.limits)
                    let params = body.params(collection: context.params["collection"] ?? "", id: context.params["id"] ?? "")
                    return try BelfryServer.json(try await store.put(params, by: .local(client.localClient ?? "")))
                }
            }
            DELETE("\(BelfryLocalPaths.documents)/:collection/:id") { request, context in
                try await Self.respond {
                    guard let store = tier.documents else { return try Self.noDocuments() }
                    let client = try Self.client(request)
                    let query = BelfryServer.queryItems(request.string(of: request.query))
                    guard let revision = query["ifRevision"].flatMap(UInt64.init), let writeId = query["writeId"] else {
                        throw DocumentStoreError.invalid("a delete names ifRevision and writeId in its query")
                    }
                    let params = DocumentDeleteParams(collection: context.params["collection"] ?? "", id: context.params["id"] ?? "",
                                                      ifRevision: revision, writeId: writeId)
                    return try BelfryServer.json(try await store.delete(params, by: .local(client.localClient ?? "")))
                }
            }
            GET(BelfryLocalPaths.runs) { request, context in
                try await runRoute(request, context) { runs, caller, _ in try BelfryServer.json(await runs.list(for: caller)) }
            }
            GET("/v1/local/projects/:projectId/run") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    try BelfryServer.json(try await runs.status(project, for: caller))
                }
            }
            POST("/v1/local/projects/:projectId/run") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    let start: RunStartRequest = try await BelfryServer.runBody(request)
                    let response = try await runs.start(project, start, for: caller)
                    return try BelfryServer.json(response, status: response.started ? .created : .ok)
                }
            }
            DELETE("/v1/local/projects/:projectId/run") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    try BelfryServer.json(try await runs.end(project, membersRevision: try BelfryServer.membersRevision(request),
                                                              run: try BelfryServer.endRunID(request), for: caller))
                }
            }
            POST("/v1/local/projects/:projectId/run/members") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    try BelfryServer.json(try await runs.addMembers(project, try await BelfryServer.runBody(request), for: caller))
                }
            }
            PUT("/v1/local/projects/:projectId/run/arrangement") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    try BelfryServer.json(try await runs.putArrangement(project, try await BelfryServer.runBody(request), for: caller))
                }
            }
            POST("/v1/local/projects/:projectId/run/slots/:slot/restart") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    try BelfryServer.json(try await runs.restart(project, slot: context.params["slot"] ?? "",
                                                                 try await BelfryServer.runBody(request), for: caller))
                }
            }
            DELETE("/v1/local/projects/:projectId/run/slots/:slot") { request, context in
                try await runRoute(request, context) { runs, caller, project in
                    try BelfryServer.json(try await runs.removeSlot(project, slot: context.params["slot"] ?? "", for: caller))
                }
            }
            POST(BelfryLocalPaths.restoreComplete) { request, _ in
                try await Self.respond {
                    let body: LocalRestoreCompleteRequest = try await Self.body(request)
                    let reaped = try await tier.restoreComplete(claimed: body.claimed, by: try Self.client(request))
                    return try BelfryServer.json(LocalRestoreCompleteResponse(reaped: reaped))
                }
            }
        }
    }

    // MARK: - Streams

    func makeStreamUpgrade() -> WebSocketUpgrade {
        let tier = self.tier
        let allowedUID = self.allowedUID
        return WebSocketUpgrade(path: BelfryPaths.stream,
                                configuration: BelfryServer.streamConfiguration(keepalive: configuration.streamKeepalive)) { socket, request in
            guard Self.admits(request.connection.peerCredentials, allowedUID: allowedUID) else {
                try await socket.close(code: .policyViolation, reason: "not permitted")
                return
            }
            let query = BelfryServer.queryItems(request.query)
            let attachment: any TerminalAttachment
            let replay: StreamReplayRequest?
            let stream: (id: String, advertisement: ClientAdvertisement, clientName: String)
            do {
                guard let id = query["terminal"], let role = TerminalRole(rawValue: query["role"] ?? "observer") else {
                    throw PTYProviderError.invalidRequest("terminal and role required")
                }
                let caller = try Self.client(name: request.headers.firstValue(named: "Belfry-Client").map { request.headers.string(of: $0) })
                let client = try BelfryServer.naming(caller, query, role: role)
                let secret = request.headers.firstValue(named: "Belfry-Secret").map { request.headers.string(of: $0) }
                let conditional = try BelfryServer.ifUncontrolled(query, role: role)
                replay = try BelfryServer.replayRequest(query)
                attachment = try await tier.attach(id, role: role, ifUncontrolled: conditional, replay: replay, for: client,
                                                   secret: secret)
                stream = (id, role == .controller ? ClientAdvertisement.parse(query) : ClientAdvertisement(),
                          client.localClient ?? client.deviceName)
            } catch let error as PTYProviderError {
                try await BelfryServer.refuse(socket, error)
                return
            }
            do {
                try await BelfryServer.relay(socket: socket, attachment: attachment, replay: replay,
                                             clientRequests: tier.clientRequests, terminal: stream.id,
                                             advertisement: stream.advertisement, clientName: stream.clientName)
            } catch {
                await attachment.detach()
                throw error
            }
            await attachment.detach()
        }
    }

    // MARK: - Helpers

    /// Runs a route, answering provider errors with their status and an oversized body with 413.
    static func respond(_ body: () async throws -> HTTPResponse) async throws -> HTTPResponse {
        do {
            return try await body()
        } catch HTTPRequestBodyError.tooLarge {
            return try BelfryServer.json(ErrorBody(error: "request body too large", code: BelfryErrorCode.tooLarge), status: HTTPStatus(code: 413))
        } catch {
            return try BelfryServer.failure(error)
        }
    }

    static func body<T: Decodable>(_ request: HTTPRequest, limit: Int = maxBodyBytes) async throws -> T {
        let body = try await request.body.collect(upTo: limit)
        let bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
        do {
            return try BelfryJSON.decoder().decodeUntrusted(T.self, from: Data(bytes))
        } catch {
            throw PTYProviderError.invalidRequest("invalid request body")
        }
    }

    /// The most bytes of a `ClientKindRequest`: a 16 KiB body may grow sixfold as a JSON string.
    static let maxRequestEnvelopeBytes = 7 * ClientKindRequests.maxBodyBytes + 1024

    /// A `ClientKindRequest`, refused unread when it nests deeper than the envelope needs.
    static func envelope(_ request: HTTPRequest) async throws -> ClientKindRequest {
        let body = try await request.body.collect(upTo: maxRequestEnvelopeBytes)
        let bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
        guard let decoded = try? BelfryJSON.decoder().decodeUntrusted(ClientKindRequest.self, from: Data(bytes),
                                                                     maxDepth: ClientKindRequests.maxRequestDepth) else {
            throw PTYProviderError.invalidRequest("invalid request body")
        }
        return decoded
    }

    /// A server without a document store answers its routes as one that predates them: 404, no `code`.
    static func noDocuments() throws -> HTTPResponse {
        try BelfryServer.json(ErrorBody(error: "this server keeps no documents"), status: .notFound)
    }

    /// A `LocalDocumentPut`: a body and summary at their largest, escaped, plus the rest. Refused
    /// unread when it nests deeper than the envelope needs (the document is a string in it).
    static func documentPut(_ request: HTTPRequest, limits: DocumentLimits) async throws -> LocalDocumentPut {
        let body = try await request.body.collect(upTo: 6 * limits.documentBytes + 4096)
        let bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
        guard let decoded = try? BelfryJSON.decoder().decodeUntrusted(LocalDocumentPut.self, from: Data(bytes), maxDepth: 2) else {
            throw DocumentStoreError.invalid("invalid request body")
        }
        return decoded
    }

    /// The 200 head now and the outcome when the call ends, the body ending with the connection.
    /// The connection closing first is the caller going away: the call is withdrawn.
    static func awaiting(_ call: ClientKindCall) -> HTTPResponse {
        var headers = HTTPFields()
        headers.append(.contentType, "application/json")
        headers.append(name: "Connection", value: "close")
        return HTTPResponse(status: .ok, headers: headers, body: .tunnel { transport, _ in
            await withTaskGroup(of: ClientKindResponse?.self) { group in
                group.addTask { await call.outcome() }
                group.addTask {
                    var buffer = ByteBuffer()
                    while true {
                        buffer.clear()
                        guard let count = try? await transport.receive(into: &buffer, maxLength: 4096), count > 0 else { return nil }
                    }
                }
                if let outcome = await group.next() ?? nil, let data = try? BelfryJSON.encoder().encode(outcome) {
                    try? await transport.send(ByteBuffer(bytes: data), endOfStream: true)
                } else {
                    call.callerGone()
                }
                await transport.close(.normal)
                group.cancelAll()
            }
        })
    }

    static func id(_ context: RouteContext) throws(PTYProviderError) -> String {
        guard let id = context.params["id"] else { throw .invalidRequest("missing id") }
        return id
    }

    static func secret(_ request: HTTPRequest) -> String? {
        request.headers.firstValue(named: "Belfry-Secret").map { request.headers.string(of: $0) }
    }

    static func client(_ request: HTTPRequest) throws(PTYProviderError) -> ClientIdentity {
        try client(name: request.headers.firstValue(named: "Belfry-Client").map { request.headers.string(of: $0) })
    }

    /// The caller's self-declared local client: 1-64 letters, digits, `-`, `_` or `.`.
    static func client(name: String?) throws(PTYProviderError) -> ClientIdentity {
        guard let name, (1...64).contains(name.utf8.count),
              name.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) })
        else {
            throw .invalidRequest("a \(BelfryHeaders.client) header naming the client is required")
        }
        return .local(name)
    }
}

public enum BelfryLocalServerError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The socket's folder isn't a 0700 folder owned by this user.
    case unsafeFolder(String, String)
    /// Something other than a stale socket is at the path: a live server, a file, a link.
    case socketInUse(String)

    public var description: String {
        switch self {
        case .unsafeFolder(let folder, let why): "unsafe socket folder \(folder): \(why)"
        case .socketInUse(let path): "\(path) is in use (a running server, or not a socket)"
        }
    }
}

/// Refuses every request and upgrade from a peer that isn't the server's user, before any route
/// or stream sees it.
struct LocalPeerGate: HTTPMiddleware {
    let allowedUID: uid_t

    func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext, next: Next) async throws -> HTTPResponse {
        guard BelfryLocalServer.admits(context.connection.peerCredentials, allowedUID: allowedUID) else {
            return try BelfryServer.json(ErrorBody(error: "not permitted: only this Mac's user may use the local tier",
                                                   code: BelfryErrorCode.notPermitted),
                                         status: HTTPStatus(code: 409))
        }
        return try await next.handle(request, context: context)
    }
}
