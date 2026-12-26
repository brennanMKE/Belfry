// BelfryServer.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
#if canImport(os)
import os
#endif
import Router
#if canImport(Security)
import Security
#endif
import WebSockets

/// The Belfry HTTP server: a REST API for listing, creating and ending terminals, and a
/// WebSocket stream per attached client. Over TLS, every connection must present a client
/// certificate whose key is in `devices`, or, while `pairing` is open, any key (to pair it); the
/// handshake fails otherwise, before any HTTP is parsed. The caller is the device whose key is
/// the connection's client certificate (`connectionPin`), looked up in `devices` on every
/// request, so a key that isn't paired reaches only `GET /v1/info` and the pairing routes.
/// Every terminal route and stream is checked against the calling device's
/// `DevicePermissions` (see `Caller`). With a `PairingCoordinator`, the server also serves the
/// PIN pairing exchange (`/v1/pairing/pin`). With an `AccountBinding`, every request but `GET /v1/info`
/// also needs the owner's bearer token (see `AccountGate`).
public struct BelfryServer: Sendable {
    public struct Configuration: Sendable {
        public var host: String
        public var port: UInt16
        /// Nil serves cleartext; only for tests and loopback development.
        public var identity: TLSIdentity?
        public var info: ServerInfo
        /// WebSocket ping/pong on terminal streams: a peer silent for `interval` is pinged, and
        /// dropped when nothing arrives within `timeout`, so a dead controller doesn't linger.
        public var streamKeepalive: WebSocketConfiguration.Keepalive?
        /// What callers may create, how fast, and how many may observe one terminal.
        public var limits: TerminalLimits
        /// macOS: how long the TLS listener (an `NWListener`) may take to bind before it is
        /// recreated, and how many listeners `run` tries before it throws `ListenerNotReady`.
        /// Under load an `NWListener` can stay in setup for good (issues 0070, 0073).
        public var listenerReadyTimeout: Duration = .seconds(10)
        public var listenerAttempts = 3
        /// Tests: makes each attempt's listener, and waits out an attempt's deadline (1-based).
        var makeListener: (@Sendable (_ host: String, _ port: UInt16, _ tls: TLSConfiguration?) throws -> ServerListener)?
        var readyDeadline: (@Sendable (_ attempt: Int) async -> Void)?

        public init(host: String = "127.0.0.1", port: UInt16 = 0, identity: TLSIdentity? = nil, info: ServerInfo,
                    streamKeepalive: WebSocketConfiguration.Keepalive? = BelfryServer.defaultStreamKeepalive,
                    limits: TerminalLimits = TerminalLimits()) {
            self.host = host
            self.port = port
            self.identity = identity
            self.info = info
            self.streamKeepalive = streamKeepalive
            self.limits = limits
        }

        /// Serves TLS with this Mac's device identity, so callers needn't build a `TLSIdentity`.
        /// Throws when the identity can't be used for TLS.
        public init(host: String = "127.0.0.1", port: UInt16 = 0, identity: DeviceIdentity, info: ServerInfo,
                    streamKeepalive: WebSocketConfiguration.Keepalive? = BelfryServer.defaultStreamKeepalive,
                    limits: TerminalLimits = TerminalLimits()) throws {
            #if canImport(Security)
            let tls = try TLSIdentity(secIdentity: identity.secIdentity)
            #else
            guard let key = identity.privateKeyPKCS8DER else { throw DeviceIdentity.Error.keyCreationFailed("the key can't be used for TLS") }
            let tls = try TLSIdentity(privateKeyDER: [UInt8](key), chainDER: [[UInt8](identity.certificateDER)])
            #endif
            self.init(host: host, port: port, identity: tls, info: info, streamKeepalive: streamKeepalive, limits: limits)
        }
    }

    /// No listener reached ready within `listenerReadyTimeout`, `attempts` times in a row.
    public struct ListenerNotReady: Error, CustomStringConvertible {
        public let attempts: Int
        public let timeout: Duration

        public var description: String {
            "the API listener didn't bind within \(timeout.components.seconds) s, \(attempts) times"
        }
    }

    /// Ping after 20 s of silence, drop 10 s later: a vanished peer is gone within about 30 s.
    public static let defaultStreamKeepalive = WebSocketConfiguration.Keepalive(interval: .seconds(20), timeout: .seconds(10))

    /// The WebSocket settings for terminal streams with `keepalive`. Shared with the browser UI.
    public static func streamConfiguration(keepalive: WebSocketConfiguration.Keepalive? = defaultStreamKeepalive,
                                           maxMessageSize: Int = 16 * 1024 * 1024) -> WebSocketConfiguration {
        WebSocketConfiguration(maxFrameSize: maxMessageSize, maxMessageSize: maxMessageSize, keepalive: keepalive)
    }

    public let configuration: Configuration
    public let provider: any PTYProvider
    public let devices: any PairedDeviceStore
    public let pairing: PairingCoordinator?
    /// Nil serves every paired device as before; set, requests also need the owner's token.
    public let account: AccountBinding?
    /// Open terminal streams and data connections, so unpairing a device or changing its
    /// permissions can drop them.
    public let liveStreams = LiveStreams()
    /// Applies `configuration.limits` to creates, per calling device.
    public let limiter: TerminalLimiter
    /// The data services on `/v1/connect`, with their own limits (`DataLimits`).
    public let dataHub: DataHub
    /// Client requests (issue 0168) to the controllers of this server's streams; share one with
    /// the local tier, where the requests come from.
    public let clientRequests: ClientRequests
    /// Running Projects (issue 0186), shared with the local tier; nil serves no run routes.
    public let runs: RunStore?
    /// Creates with a `requestID`, by device (issue 0226).
    public let createOnce: CreateOnce

    /// `limiter` defaults to a new one for `configuration.limits`; pass one to share rate buckets
    /// with another server or to inject a clock. `dataHub` defaults to one with no services.
    public init(configuration: Configuration, provider: any PTYProvider, devices: any PairedDeviceStore,
                pairing: PairingCoordinator? = nil, account: AccountBinding? = nil, limiter: TerminalLimiter? = nil,
                dataHub: DataHub? = nil, clientRequests: ClientRequests = ClientRequests(), runs: RunStore? = nil,
                createOnce: CreateOnce = CreateOnce()) {
        self.createOnce = createOnce
        self.clientRequests = clientRequests
        self.runs = runs
        self.configuration = configuration
        self.provider = provider
        self.devices = devices
        self.pairing = pairing
        self.account = account
        self.limiter = limiter ?? TerminalLimiter(limits: configuration.limits)
        self.dataHub = dataHub ?? DataHub()
    }

    /// Records the owner from a recent sign-in on this Mac (see `AccountBinding.bindOwner`).
    /// Open streams are dropped, so each is checked against the new owner when it reconnects.
    @discardableResult
    public func bindOwner(token: String) async throws(AccountError) -> AccountOwner {
        guard let account else { throw .noOwner }
        let previous = account.owner
        let owner = try await account.bindOwner(token: token)
        if previous != owner { liveStreams.dropAll(reason: BelfryCloseReason.ownerChanged) }
        return owner
    }

    /// Forgets the owner: until one is bound again every request but `GET /v1/info` is refused,
    /// and open streams are dropped. Throws `.storeFailed`, and changes nothing, when the store
    /// can't be written.
    public func unbindOwner() throws(AccountError) {
        try account?.unbindOwner()
        liveStreams.dropAll(reason: BelfryCloseReason.ownerRemoved)
    }

    /// Changes a paired device's permissions and saves them. When a permission is taken away,
    /// the device's data connections, and the terminal streams it may no longer hold in their
    /// role (`Caller.mayHold`), are closed with `BelfryCloseCode.permissionsChanged` (4001), so
    /// its clients reconnect and are checked against the new permissions; streams it may still
    /// hold stay open. When only permissions are granted and that changes the
    /// capabilities `dataHub` offers the device, or which terminals `terminals/1` may show it, only its data connections are closed with 4001,
    /// so their next `hello` lists the new services; a grant takes nothing from an open terminal
    /// stream. REST requests are checked against the store every time. Returns the updated
    /// device, or nil when `pin` isn't paired. Throws the store's error, and changes nothing,
    /// when the store can't be written.
    @discardableResult
    public func setPermissions(_ permissions: DevicePermissions, for pin: KeyPin) throws -> PairedDevice? {
        guard var device = devices.device(for: pin) else { return nil }
        let before = Caller(device: device)
        let pushesTerminals = dataHub.services.contains { $0 is TerminalsDataService }
        let removed = !device.permissions.subtracting(permissions).isEmpty
        device.permissions = permissions
        try devices.save(device)
        if removed {
            let after = Caller(device: device)
            liveStreams.drop(pin, .permissionsChanged, kinds: [.data])
            liveStreams.drop(pin, .permissionsChanged, kinds: [.terminal]) { after.mayHold($0.role, on: $0.terminal) }
        } else if dataHub.capabilities(for: before) != dataHub.capabilities(for: Caller(device: device))
                    || pushesTerminals && !before.seesTheSameTerminals(as: Caller(device: device)) {
            liveStreams.drop(pin, .permissionsChanged, kinds: [.data])
        }
        return device
    }

    /// Removes a paired device and drops its open terminal streams; its next handshake fails,
    /// and its requests on a connection already open are refused. Returns how many streams were
    /// dropped. Throws the store's error, and drops nothing, when the store can't be written.
    @discardableResult
    public func unpair(_ pin: KeyPin) throws -> Int {
        try devices.remove(pin)
        return liveStreams.drop(pin, .unpaired)
    }

    /// Runs until `shutdown` resolves, then drains. `onListening` gets the bound addresses.
    public func run(onListening: @escaping @Sendable ([String]) -> Void = { _ in },
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        let devices = self.devices
        let pairing = self.pairing
        var tls: TLSConfiguration?
        if let identity = configuration.identity {
            tls = TLSConfiguration(
                identity: identity,
                minimumVersion: .v1_3,
                // The handshake proves the client holds the key. An unpaired key gets in only
                // while pairing is open, and then reaches only `/v1/info` and pairing: every
                // other route resolves the caller against `devices` and refuses it.
                clientAuthentication: .init(required: true) { chain in
                    guard let leaf = chain.first, let pin = try? KeyPin(certificateDER: Data(leaf)) else {
                        Self.logger.notice("\(LogText.tlsClient(pinHex: nil, admitted: nil), privacy: .public)")
                        return false
                    }
                    let admitted: String? = if let device = devices.device(for: pin) {
                        "paired device \(LogText.name(device.name))"
                    } else if pairing?.acceptsNewDevices == true {
                        "unpaired, to pair (the window is open)"
                    } else {
                        nil
                    }
                    Self.logger.notice("\(LogText.tlsClient(pinHex: pin.hex, admitted: admitted), privacy: .public)")
                    return admitted != nil
                })
        }
        #if canImport(Network)
        // Off loopback, the TLS listener moves to loopback behind a BSD-socket relay (see TCPRelay).
        let relayed = !TCPRelay.isLoopback(configuration.host)
        let bindHost = relayed ? "127.0.0.1" : configuration.host
        let bindPort = relayed ? 0 : configuration.port
        let router = try makeRouter()
        let stream = makeStreamUpgrade()
        let connect = makeDataUpgrade()
        let gate = account.map { AccountGate(account: $0) }
        let makeListener = configuration.makeListener ?? { host, port, tls in
            .byteStream(try TCPListener(configuration: .init(host: host, port: port), tls: tls))
        }
        let timeout = configuration.listenerReadyTimeout
        let deadline = configuration.readyDeadline ?? { _ in try? await Task.sleep(for: timeout) }
        let attempts = max(1, configuration.listenerAttempts)
        // `shutdown` runs in its own task so the startup race can watch it. Cancelling this task
        // cancels that one, as when it was a child, so a `shutdown` that ends on cancellation
        // still ends the run.
        let stopping = OnceSignal()
        let watcher = Task {
            await shutdown()
            stopping.fire()
        }

        // Each attempt gets a new listener and server; one that misses its deadline is shut down
        // and left behind rather than awaited, since a stuck `NWListener` may never return.
        var started: (shutdown: @Sendable () -> Void, run: Task<Void, any Error>, addresses: [TransportAddress])?
        for attempt in 1...attempts {
            let server = Server(listeners: [try makeListener(bindHost, bindPort, tls)], protocols: [HTTP1()]) {
                if let gate { gate }
                stream
                connect
                router
            }
            let run = Task { try await server.run() }
            let start = await withTaskCancellationHandler {
                await ListenerStartup.first(ready: { try await server.waitUntilRunning() }, deadline: { await deadline(attempt) },
                                            stopping: stopping)
            } onCancel: {
                watcher.cancel()
            }
            switch start {
            case .ready(let addresses):
                started = ({ server.requestShutdown() }, run, addresses)
            case .failed(let error):
                watcher.cancel()
                throw error
            case .stopped:
                server.requestShutdown()
                run.cancel()
                return
            case .deadline:
                Self.logger.error("the API listener didn't bind within \(timeout.components.seconds, privacy: .public) s (attempt \(attempt, privacy: .public) of \(attempts, privacy: .public)); \(attempt < attempts ? "recreating it" : "giving up", privacy: .public)")
                server.requestShutdown()
                run.cancel()
            }
            if started != nil { break }
        }
        guard let started else {
            watcher.cancel()
            throw ListenerNotReady(attempts: attempts, timeout: timeout)
        }

        let run = started.run
        let host = configuration.host
        let port = configuration.port
        let relayHolder = RelayHolder()
        try await withThrowingDiscardingTaskGroup { group in
            group.addTask {
                try await withTaskCancellationHandler { try await run.value } onCancel: { run.cancel() }
            }
            group.addTask {
                guard relayed else {
                    onListening(started.addresses.map { "\($0)" })
                    return
                }
                guard let target = started.addresses.first else { throw TransportError.closed }
                var attempt = 1
                while true {
                    let relay = try TCPRelay(host: host, port: port, targetHost: target.host, targetPort: target.port)
                    guard await relayHolder.set(relay) else { return }
                    let bound: UInt16
                    do {
                        bound = try await relay.start()
                    } catch TransportError.failed(code: EADDRINUSE) where port == 0 && attempt < TCPRelay.bindAttempts {
                        // Port 0 landed on a port a loopback listener holds (see TCPRelay.start): take the next.
                        attempt += 1
                        continue
                    }
                    onListening(["\(TransportAddress(host: TCPRelay.bindHost(host), port: bound))"])
                    await relay.run()
                    return
                }
            }
            group.addTask {
                await withTaskCancellationHandler { await stopping.wait() } onCancel: { watcher.cancel() }
                started.shutdown()
                await relayHolder.close()
            }
        }
        #else
        // Linux: PhotonHTTP's OpenSSL listener, with the same verify closure; no relay is needed.
        // `0.0.0.0` binds `::`, which takes IPv4 too (net.ipv6.bindv6only is 0 by default), so the
        // tailnet's IPv6 address answers as on macOS.
        let host = configuration.host == "0.0.0.0" ? "::" : configuration.host
        let listenerConfiguration = BSDSocketListener.Configuration(host: host, port: configuration.port)
        let listener: ServerListener = if let tls {
            .byteStream(try TLSSocketListener(configuration: listenerConfiguration, tls: tls), name: "https")
        } else {
            .byteStream(try BSDSocketListener(configuration: listenerConfiguration), name: "http")
        }
        let router = try makeRouter()
        let stream = makeStreamUpgrade()
        let connect = makeDataUpgrade()
        let gate = account.map { AccountGate(account: $0) }
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            if let gate { gate }
            stream
            connect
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
        #endif
    }

    #if canImport(Network)
    /// The relay, once made, so shutdown can close it even if it is made after shutdown began.
    private actor RelayHolder {
        private var relay: TCPRelay?
        private var closed = false

        func set(_ relay: TCPRelay) async -> Bool {
            if closed {
                await relay.close()
                return false
            }
            self.relay = relay
            return true
        }

        func close() async {
            closed = true
            await relay?.close()
        }
    }
    #endif

    // MARK: - REST

    /// `info` as served: with the account requirements when the server is bound, and its
    /// features and the data hub's services as its capabilities when it has any.
    func served(_ info: ServerInfo) -> ServerInfo {
        var info = info
        if let account { info.account = account.configuration.requirements }
        let runCapabilities = [ServerCapability.projectsRuns, ServerCapability.projectsRunsAdoptOnly,
                               ServerCapability.projectsRunsStartOnce, ServerCapability.projectsRunsEndNamesRun,
                               ServerCapability.projectsRunsRestartOnce, ServerCapability.projectsRunsRestartReplaces,
                               ServerCapability.projectsRunsRestartSize, ServerCapability.projectsRunsStartSkipsEnding]
        let capabilities = Self.features(of: provider) + dataHub.capabilities + (runs != nil ? runCapabilities : [])
        if !capabilities.isEmpty { info.capabilities = capabilities }
        if info.instanceID != nil, !(info.capabilities ?? []).contains(ServerCapability.serverInstanceID) {
            info.capabilities = (info.capabilities ?? []) + [ServerCapability.serverInstanceID]
        }
        if info.instance != nil, !(info.capabilities ?? []).contains(ServerCapability.serverInstance) {
            info.capabilities = (info.capabilities ?? []) + [ServerCapability.serverInstance]
        }
        if pairing?.offersPIN == true, !(info.capabilities ?? []).contains(ServerCapability.pairingPIN) {
            info.capabilities = (info.capabilities ?? []) + [ServerCapability.pairingPIN]
        }
        if let documents = dataHub.services.lazy.compactMap({ $0 as? DocumentsDataService }).first {
            info.documentLimits = documents.store.limits
        }
        info.outputKeptBytes = info.outputKeptBytes ?? provider.outputKeptBytes
        return info
    }

    /// `GET /v1/info` as this server answers it, capabilities included (for Bonjour TXT).
    public var servedInfo: ServerInfo { served(configuration.info) }

    /// The `ServerCapability` entries `provider` supports.
    static func features(of provider: any PTYProvider) -> [String] {
        (provider.attachesIfUncontrolled ? [ServerCapability.streamIfUncontrolled] : [])
            + (provider.tracksOutputOffsets ? [ServerCapability.streamReplayTruncation] : [])
            + [ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus,
               ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription]
            + (provider.keepsTerminalRecords ? [ServerCapability.terminalRecords] : [])
            + (provider.numbersTerminals ? [ServerCapability.terminalNumbers] : [])
            + (provider.reportsEndTimes ? [ServerCapability.terminalsEndedAt] : [])
            + (provider.releasesControl ? [ServerCapability.terminalRelease] : [])
            + [ServerCapability.openLink, ServerCapability.clientRequests, ServerCapability.terminalsBatch,
               ServerCapability.terminalsCreateOnce]
            + (provider.typesInput ? [ServerCapability.terminalsInput] : [])
            + (provider.typesInput && provider.pastesInput ? [ServerCapability.terminalsInputPaste] : [])
            + (provider.restoresModes ? [ServerCapability.streamModes] : [])
            + (provider.reportsInputProgress ? [ServerCapability.streamInputProgress] : [])
            + (provider.reportsControl ? [ServerCapability.streamControl] : [])
            + (provider.namesControllerStreams ? [ServerCapability.streamControllerStream] : [])
    }

    func makeRouter() throws -> Router {
        let provider = self.provider
        let info = served(configuration.info)
        let pairing = self.pairing
        let devices = self.devices
        let limiter = self.limiter
        let runs = self.runs
        let clientRequests = self.clientRequests
        let createOnce = self.createOnce
        @Sendable func caller(_ context: RouteContext) throws(PTYProviderError) -> Caller {
            try Caller.resolve(Self.connectionPin(context.connection), in: devices)
        }
        @Sendable func runRoute(_ context: RouteContext, _ body: (RunStore, RunCaller, String) async throws -> HTTPResponse) async throws
            -> HTTPResponse {
            guard let runs else { return try Self.json(ErrorBody(error: "no such route"), status: .notFound) }
            do {
                return try await body(runs, .device(try caller(context)), context.params["projectId"] ?? "")
            } catch {
                return try Self.failure(error)
            }
        }
        return try Router {
            GET(BelfryPaths.info) { _, _ in
                try Self.json(info)
            }
            GET(BelfryPaths.device) { _, context in
                do {
                    let caller = try caller(context)
                    var info = caller.info
                    info.usage = await limiter.usage(for: caller.identity, in: provider)
                    return try Self.json(info)
                } catch {
                    return try Self.failure(error)
                }
            }
            GET(BelfryPaths.terminals) { request, context in
                let filter: TerminalFilter
                do throws(TerminalFilter.FilterError) {
                    filter = try Self.terminalFilter(request.string(of: request.query))
                } catch {
                    return try Self.json(ErrorBody(error: error.message, code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    return try Self.json(await provider.terminals().filter {
                        caller.canSee($0) && filter.matches($0)
                    })
                } catch {
                    return try Self.failure(error)
                }
            }
            POST(BelfryPaths.terminals) { request, context in
                let body = try await request.body.collect(upTo: 64 * 1024)
                let bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
                guard var create = try? BelfryJSON.decoder().decodeUntrusted(CreateTerminalRequest.self, from: Data(bytes)) else {
                    return try Self.json(ErrorBody(error: "invalid request body", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.checkCreate()
                    try Self.validate(create, for: provider)
                    let purpose = create.purpose ?? .interactive
                    create.purpose = purpose
                    let identity = caller.identity, request = create
                    let created = try await createOnce.run(caller: identity, requestID: request.requestID) {
                        try await runs?.admit(request)
                        let created = try await limiter.create(purpose, for: identity, in: provider) {
                            try await provider.create(request, for: identity)
                        }
                        try await RunStore.join(created, by: identity, in: runs)
                        return created
                    }
                    return try Self.json(created, status: .created)
                } catch {
                    return try Self.failure(error)
                }
            }
            POST(BelfryPaths.terminalsBatch) { request, context in
                let bytes: [UInt8]
                do {
                    let body = try await request.body.collect(upTo: TerminalBatch.maxBodyBytes)
                    bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
                } catch {
                    return try Self.json(ErrorBody(error: "request body too large", code: BelfryErrorCode.tooLarge), status: HTTPStatus(code: 413))
                }
                guard let batch = try? BelfryJSON.decoder().decodeUntrusted(BatchCreateTerminalsRequest.self, from: Data(bytes)) else {
                    return try Self.json(ErrorBody(error: "invalid request body", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.checkCreate()
                    if let problem = batch.problem { throw PTYProviderError.invalidRequest(problem) }
                    let identity = caller.identity
                    let response = try await createOnce.run(caller: identity, requestID: batch.requestID) {
                        for item in batch.terminals { try await runs?.admit(item) }
                        let response = try await TerminalBatch.create(batch, defaultPurpose: .interactive, for: identity,
                                                                      provider: provider, limiter: limiter)
                        for created in response.created { try? await runs?.joined(created, by: identity) }
                        return response
                    }
                    return try Self.json(response, status: .created)
                } catch {
                    return try Self.failure(error)
                }
            }
            GET("\(BelfryPaths.terminals)/:id") { _, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    let answers = await TerminalStatusLookup.statuses([id], in: provider) { caller.canSee(creator: $0) }
                    return try Self.json(answers.first ?? .unknown(id))
                } catch {
                    return try Self.failure(error)
                }
            }
            POST(BelfryPaths.terminalStatus) { request, context in
                guard let query: TerminalStatusRequest = try await Self.decode(request) else {
                    return try Self.json(ErrorBody(error: "invalid request body", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                if let problem = TerminalStatusLookup.problem(with: query) {
                    return try Self.json(ErrorBody(error: problem, code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    return try Self.json(TerminalStatusResponse(terminals: await TerminalStatusLookup.statuses(query.ids, in: provider) {
                        caller.canSee(creator: $0)
                    }))
                } catch {
                    return try Self.failure(error)
                }
            }
            GET("\(BelfryPaths.terminals)/:id/output") { request, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.check(.observe, on: try await Self.terminal(id, in: provider))
                    let read = try TerminalOutputReader.request(fromQuery: request.string(of: request.query))
                    return try TerminalOutputReader.response(try await TerminalOutputReader.read(id, read, from: provider))
                } catch {
                    return try Self.failure(error)
                }
            }
            GET("\(BelfryPaths.terminals)/:id/requests") { _, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    try caller(context).check(.observe, on: try await Self.terminal(id, in: provider))
                    return try Self.json(await clientRequests.requestState(of: id))
                } catch {
                    return try Self.failure(error)
                }
            }
            PATCH("\(BelfryPaths.terminals)/:id/tags") { request, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                guard let change: TerminalTagsRequest = try await Self.decode(request) else {
                    return try Self.json(ErrorBody(error: "invalid request body", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.check(.control, on: try await Self.terminal(id, in: provider))
                    let tags = try await ProcessAccess(provider: provider)
                        .updateTags(id, add: change.add, remove: change.remove, by: caller.identity, secret: nil)
                    return try Self.json(TerminalTagsResponse(tags: tags))
                } catch {
                    return try Self.failure(error)
                }
            }
            PATCH("\(BelfryPaths.terminals)/:id/description") { request, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                guard let change: TerminalDescriptionRequest = try await Self.decode(request) else {
                    return try Self.json(ErrorBody(error: "invalid request body", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.check(.control, on: try await Self.terminal(id, in: provider))
                    let description = try await ProcessAccess(provider: provider)
                        .updateDescription(id, to: change.description, by: caller.identity, secret: nil)
                    return try Self.json(TerminalDescriptionResponse(description: description))
                } catch {
                    return try Self.failure(error)
                }
            }
            POST("\(BelfryPaths.terminals)/:id/forget") { _, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.check(.forget, on: try await Self.terminal(id, in: provider))
                    try await provider.forget(id, by: caller.identity)
                    return HTTPResponse(status: .noContent)
                } catch {
                    return try Self.failure(error)
                }
            }
            POST(BelfryPaths.pairingPIN) { request, context in
                guard let pairing, pairing.offersPIN else { return try Self.pinFailure(PINPairingFailure.notOffered) }
                guard let start: PINPairingStartRequest = try await Self.decode(request) else {
                    return try Self.pinFailure(PINPairingFailure.invalidRequest("invalid request body"))
                }
                do {
                    return try Self.json(try await pairing.startPIN(start, connectionKey: Self.connectionPublicKey(context.connection)),
                                         status: .created)
                } catch {
                    return try Self.pinFailure(error)
                }
            }
            POST("\(BelfryPaths.pairingPIN)/:id/share") { request, context in
                guard let pairing, pairing.offersPIN else { return try Self.pinFailure(PINPairingFailure.notOffered) }
                guard let id = context.params["id"], let share: PINPairingShareRequest = try await Self.decode(request) else {
                    return try Self.pinFailure(PINPairingFailure.invalidRequest("invalid request body"))
                }
                do {
                    return try Self.json(try await pairing.sharePIN(id, share, connectionKey: Self.connectionPublicKey(context.connection)))
                } catch {
                    return try Self.pinFailure(error)
                }
            }
            POST("\(BelfryPaths.pairingPIN)/:id/confirm") { request, context in
                guard let pairing, pairing.offersPIN else { return try Self.pinFailure(PINPairingFailure.notOffered) }
                guard let id = context.params["id"], let confirm: PINPairingConfirmRequest = try await Self.decode(request) else {
                    return try Self.pinFailure(PINPairingFailure.invalidRequest("invalid request body"))
                }
                do {
                    return try Self.json(try await pairing.confirmPIN(id, confirm, connectionKey: Self.connectionPublicKey(context.connection)))
                } catch {
                    return try Self.pinFailure(error)
                }
            }
            DELETE("\(BelfryPaths.pairingPIN)/:id") { _, context in
                guard let pairing, pairing.offersPIN else { return try Self.pinFailure(PINPairingFailure.notOffered) }
                guard let id = context.params["id"] else {
                    return try Self.pinFailure(PINPairingFailure.invalidRequest("missing id"))
                }
                await pairing.cancelPIN(id, connectionKey: Self.connectionPublicKey(context.connection))
                return HTTPResponse(status: .noContent)
            }
            GET(BelfryPaths.runs) { _, context in
                try await runRoute(context) { runs, caller, _ in try Self.json(await runs.list(for: caller)) }
            }
            GET("/v1/projects/:projectId/run") { _, context in
                try await runRoute(context) { runs, caller, project in try Self.json(try await runs.status(project, for: caller)) }
            }
            POST("/v1/projects/:projectId/run") { request, context in
                try await runRoute(context) { runs, caller, project in
                    let start: RunStartRequest = try await Self.runBody(request)
                    let response = try await runs.start(project, start, for: caller)
                    return try Self.json(response, status: response.started ? .created : .ok)
                }
            }
            DELETE("/v1/projects/:projectId/run") { request, context in
                try await runRoute(context) { runs, caller, project in
                    try Self.json(try await runs.end(project, membersRevision: try Self.membersRevision(request), run: try Self.endRunID(request), for: caller))
                }
            }
            POST("/v1/projects/:projectId/run/members") { request, context in
                try await runRoute(context) { runs, caller, project in
                    try Self.json(try await runs.addMembers(project, try await Self.runBody(request), for: caller))
                }
            }
            PUT("/v1/projects/:projectId/run/arrangement") { request, context in
                try await runRoute(context) { runs, caller, project in
                    try Self.json(try await runs.putArrangement(project, try await Self.runBody(request), for: caller))
                }
            }
            POST("/v1/projects/:projectId/run/slots/:slot/restart") { request, context in
                try await runRoute(context) { runs, caller, project in
                    try Self.json(try await runs.restart(project, slot: context.params["slot"] ?? "", try await Self.runBody(request),
                                                         for: caller))
                }
            }
            DELETE("/v1/projects/:projectId/run/slots/:slot") { _, context in
                try await runRoute(context) { runs, caller, project in
                    try Self.json(try await runs.removeSlot(project, slot: context.params["slot"] ?? "", for: caller))
                }
            }
            DELETE("\(BelfryPaths.terminals)/:id") { _, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id", code: BelfryErrorCode.invalidRequest), status: .badRequest)
                }
                do {
                    let caller = try caller(context)
                    try caller.check(.terminate, on: try await Self.terminal(id, in: provider))
                    try await provider.terminate(id, by: caller.identity)
                    return HTTPResponse(status: .noContent)
                } catch {
                    return try Self.failure(error)
                }
            }
        }
    }

    // MARK: - Streams

    func makeStreamUpgrade() -> WebSocketUpgrade {
        let provider = self.provider
        let liveStreams = self.liveStreams
        let devices = self.devices
        let maxObservers = configuration.limits.maxObservers
        let clientRequests = self.clientRequests
        return WebSocketUpgrade(path: BelfryPaths.stream,
                                configuration: Self.streamConfiguration(keepalive: configuration.streamKeepalive)) { socket, request in
            let query = Self.queryItems(request.query)
            let pin = Self.connectionPin(request.connection)
            var ticket = liveStreams.ticket(pin, kind: .terminal)
            let caller: Caller
            do throws(PTYProviderError) {
                caller = try Caller.resolve(pin, in: devices)
                if let id = query["terminal"], let role = TerminalRole(rawValue: query["role"] ?? "observer") {
                    let terminal = try await Self.terminal(id, in: provider)
                    try caller.check(role == .controller ? .control : .observe, on: terminal)
                    ticket.target = LiveStreams.Target(terminal: terminal, role: role)
                }
            } catch {
                try await Self.refuse(socket, error)
                return
            }
            try await Self.serveStream(socket: socket, query: request.query, provider: provider, client: caller.identity,
                                       liveStreams: liveStreams, ticket: ticket, maxObservers: maxObservers,
                                       clientRequests: clientRequests)
        }
    }

    /// `/v1/connect`: the multiplexed data connection, behind the same gates as `/v1/stream` (the
    /// pinned client certificate of a paired device, and the owner's token on a bound server).
    func makeDataUpgrade() -> WebSocketUpgrade {
        let hub = dataHub
        let devices = self.devices
        let liveStreams = self.liveStreams
        let configuration = Self.streamConfiguration(keepalive: self.configuration.streamKeepalive,
                                                     maxMessageSize: hub.limits.maxMessageBytes)
        return WebSocketUpgrade(path: DataConnectionProtocol.path, configuration: configuration) { socket, request in
            let inbound = socket.messages.compactMap { @Sendable message -> Data? in
                guard case .binary(let buffer) = message else { return nil }
                return buffer.withReadableSpan { span in Data((0..<span.count).map { span[$0] }) }
            }
            await hub.serve(transport: WebSocketDataTransport(socket: socket), inbound: inbound,
                            pin: Self.connectionPin(request.connection), devices: devices, liveStreams: liveStreams)
        }
    }

    /// Tells the client why in an `error` frame, then closes the stream: 4002 with
    /// `BelfryCloseReason.controlled` for `controlled`, else 1008 with the message.
    static func refuse(_ socket: WebSocket, _ error: PTYProviderError) async throws {
        let message = message(for: error)
        let (code, reason) = if case .controlled = error {
            (BelfryCloseCode.controlled, BelfryCloseReason.controlled)
        } else {
            (BelfryCloseCode.policy, message)
        }
        logger.notice("\(LogText.refused(code, "stream: " + message), privacy: .public)")
        if case .refused(let refusal) = error {
            try await socket.send(binary: ByteBuffer(bytes: StreamFrame.refusal(refusal).encoded()))
        }
        try await socket.send(binary: ByteBuffer(bytes: StreamFrame.error(message).encoded()))
        try await socket.close(code: WebSocketCloseCode(rawValue: UInt16(code)), reason: closeReason(reason))
    }

    /// Whether a `/v1/stream` query asks to take control only when nobody else holds it
    /// (`ifUncontrolled=1`, with `role=controller`).
    static func ifUncontrolled(_ query: [String: String], role: TerminalRole) throws(PTYProviderError) -> Bool {
        switch query[BelfryPaths.ifUncontrolled] {
        case nil, "0": return false
        case "1" where role == .controller: return true
        case "1": throw .invalidRequest("ifUncontrolled needs role=controller")
        default: throw .invalidRequest("ifUncontrolled must be 1 or 0")
        }
    }

    /// `client` with a controller attach's `stream` and `replaces` (issue 0243), each a UUID
    /// (`ControllerStreamName`); `replaces` needs `stream`. Both are checked on every role and
    /// kept only for a controller.
    static func naming(_ client: ClientIdentity, _ query: [String: String], role: TerminalRole) throws(PTYProviderError) -> ClientIdentity {
        func name(_ key: String) throws(PTYProviderError) -> String? {
            guard let value = query[key] else { return nil }
            guard let name = ControllerStreamName.parse(value) else { throw .invalidRequest("\(key) must be a UUID") }
            return name
        }
        let stream = try name(BelfryPaths.streamName)
        let replaces = try name(BelfryPaths.replaces)
        if replaces != nil, stream == nil { throw .invalidRequest("replaces needs stream") }
        guard role == .controller else { return client }
        var named = client
        named.controllerStream = stream
        named.replacesStream = replaces
        return named
    }

    /// A `/v1/stream` query's `since` and `resume` (`StreamReplayRequest.parse`).
    static func replayRequest(_ query: [String: String]) throws(PTYProviderError) -> StreamReplayRequest? {
        do {
            return try StreamReplayRequest.parse(query)
        } catch {
            throw .refused(StreamRefusal(reason: StreamRefusalReason.badReplayParams, message: error.message))
        }
    }

    /// Before attaching: the provider must track offsets, and `since` must not be past the
    /// terminal's output. Offsets never decrease, so a `since` that passes here still holds at
    /// the attach. An unknown id passes, for `attach` to report.
    public static func checkReplay(_ request: StreamReplayRequest?, _ id: String,
                                   provider: any PTYProvider) async throws(PTYProviderError) {
        guard let request else { return }
        guard provider.tracksOutputOffsets else { throw offsetsUnsupported }
        if let current = await provider.outputOffset(of: id), request.since > current {
            throw sincePastEnd(request.since, current)
        }
    }

    static let offsetsUnsupported = PTYProviderError.refused(
        StreamRefusal(reason: StreamRefusalReason.offsetsUnsupported, message: "this server can't report output offsets"))

    static func sincePastEnd(_ since: UInt64, _ end: UInt64) -> PTYProviderError {
        .refused(StreamRefusal(reason: StreamRefusalReason.sincePastEnd, message: "since \(since) is past the terminal's output (\(end))"))
    }

    /// After attaching: the attachment must carry its offset. The caller detaches when this throws.
    static func verifyReplay(_ request: StreamReplayRequest?, _ attachment: any TerminalAttachment) throws(PTYProviderError) {
        guard let request else { return }
        guard let end = attachment.replayEndOffset else { throw offsetsUnsupported }
        guard request.since <= end else { throw sincePastEnd(request.since, end) }
    }

    /// Refuses another observer on a terminal that already has `max`, from a snapshot: only the
    /// default capped `PTYProvider.attach` uses it. An unknown id passes, for `attach` to report.
    public static func checkObservers(_ id: String, provider: any PTYProvider, max: Int) async throws(PTYProviderError) {
        guard let terminal = await provider.terminals().first(where: { $0.id == id }), terminal.observerCount >= max else { return }
        throw .tooManyObservers(id, max: max)
    }

    /// The terminal with `id` as the provider lists it.
    static func terminal(_ id: String, in provider: any PTYProvider) async throws(PTYProviderError) -> TerminalInfo {
        guard let terminal = await provider.terminals().first(where: { $0.id == id }) else { throw .notFound(id) }
        return terminal
    }

    /// Runs one terminal stream on an accepted WebSocket: attach with the `terminal` and `role`
    /// query items, send the opening frames, then relay live frames out and checked client
    /// frames in until either side ends. Shared with the browser UI. With `liveStreams`, the
    /// stream is registered under the client's key before it attaches, so unpairing can drop it;
    /// `ticket`, taken before the caller was checked, closes it when a drop came in between. A controller attach
    /// to a `creatorOnly` process is checked with `ProcessAccess.checkControl` and `secret`. An
    /// observer past `maxObservers` is refused, by the provider in the attach step; a controller
    /// that takes over a terminal at the cap detaches the old controller (4004,
    /// `BelfryCloseCode.displaced`) instead of demoting it. With `ifUncontrolled=1`, a terminal another
    /// client controls is refused with 4002 (`BelfryCloseCode.controlled`) and nothing changes.
    /// With `since` (`StreamReplayRequest`), the stream opens with a `.replayPosition`; a bad
    /// value, a `since` past the terminal's output, or a provider without offsets is refused with
    /// an `error` frame and 1008 before anything is attached.
    public static func serveStream(socket: WebSocket, query: String, provider: any PTYProvider,
                                   client caller: ClientIdentity, liveStreams: LiveStreams? = nil, ticket: LiveStreams.Ticket? = nil,
                                   secret: String? = nil, maxObservers: Int = TerminalLimits().maxObservers,
                                   clientRequests: ClientRequests? = nil) async throws {
        let ticket = ticket ?? liveStreams?.ticket(caller.keyHash.map(KeyPin.init(hex:)), kind: .terminal)
        let query = queryItems(query)
        guard let id = query["terminal"], let role = TerminalRole(rawValue: query["role"] ?? "observer") else {
            try await socket.close(code: .policyViolation, reason: "terminal and role required")
            return
        }
        do throws(PTYProviderError) {
            if role == .controller {
                try await ProcessAccess(provider: provider).checkControl(id, by: caller, secret: secret)
            }
        } catch {
            try await refuse(socket, error)
            return
        }
        let conditional: Bool
        let replay: StreamReplayRequest?
        let client: ClientIdentity
        do throws(PTYProviderError) {
            client = try naming(caller, query, role: role)
            conditional = try ifUncontrolled(query, role: role)
            replay = try replayRequest(query)
            try await checkReplay(replay, id, provider: provider)
        } catch {
            try await refuse(socket, error)
            return
        }
        var registration: LiveStreams.Registration?
        if let liveStreams, let ticket {
            let admission = liveStreams.register(ticket) { drop in
                Task { try? await socket.close(code: WebSocketCloseCode(rawValue: UInt16(drop.code)), reason: closeReason(drop.reason)) }
            }
            switch admission {
            case .registered(let registered): registration = registered
            case .dropped(let drop):
                logger.notice("\(LogText.refused(drop.code, "stream: " + drop.reason), privacy: .public)")
                try await socket.close(code: WebSocketCloseCode(rawValue: UInt16(drop.code)), reason: closeReason(drop.reason))
                return
            }
        }
        defer { registration.map { liveStreams?.unregister($0) } }
        let attachment: any TerminalAttachment
        do {
            attachment = try await provider.attach(id, role: role, ifUncontrolled: conditional, maxObservers: maxObservers, for: client)
        } catch let error as PTYProviderError where error.isControlled || error == .tooManyObservers(id, max: maxObservers) {
            try await refuse(socket, error)
            return
        } catch {
            try await socket.close(code: .policyViolation, reason: closeReason("\(error)"))
            return
        }
        do throws(PTYProviderError) {
            try verifyReplay(replay, attachment)
        } catch {
            await attachment.detach()
            try await refuse(socket, error)
            return
        }
        let opened = Date()
        logger.notice("\(LogText.streamOpened(id, role: role, client: client.creator), privacy: .public)")
        defer {
            let seconds = Int(Date().timeIntervalSince(opened))
            logger.notice("\(LogText.streamClosed(id, role: role, client: client.creator, seconds: seconds), privacy: .public)")
        }
        do {
            try await relay(socket: socket, attachment: attachment, replay: replay, clientRequests: clientRequests, terminal: id,
                            advertisement: role == .controller ? ClientAdvertisement.parse(query) : ClientAdvertisement(),
                            clientName: client.localClient ?? client.deviceName)
        } catch {
            await attachment.detach()
            throw error
        }
        await attachment.detach()
    }

    /// Relays one attached stream. With `clientRequests`, the stream is registered there for
    /// `terminal` with what its query advertised (`ClientAdvertisement`, issue 0168): requests reach
    /// it as `.clientRequest` frames while it is the controller, and its `.clientReply` frames go
    /// back there, never to the provider.
    static func relay(socket: WebSocket, attachment: any TerminalAttachment, replay: StreamReplayRequest? = nil,
                      clientRequests: ClientRequests? = nil, terminal: String = "",
                      advertisement: ClientAdvertisement = ClientAdvertisement(), clientName: String = "") async throws {
        let (outbox, sink) = AsyncStream<StreamFrame>.makeStream()
        let registration = clientRequests?.register(terminal: terminal, advertisement: advertisement, clientName: clientName,
                                                    role: { await attachment.role }, deliver: { sink.yield($0) })
        defer {
            if let registration { clientRequests?.unregister(registration) }
            sink.finish()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            if registration != nil {
                group.addTask {
                    // Ends only when the relay is cancelled: the sink finishes after the group.
                    for await frame in outbox {
                        try await socket.send(binary: ByteBuffer(bytes: frame.encoded()))
                    }
                }
            }
            group.addTask {
                for frame in openingFrames(for: attachment, replay: replay) {
                    try await socket.send(binary: ByteBuffer(bytes: frame.encoded()))
                }
                var last: StreamFrame?
                for await frame in attachment.frames where StreamGate.isLiveServerFrame(frame) {
                    if case .role(.observer) = frame, let registration { clientRequests?.demoted(registration) }
                    try await socket.send(binary: ByteBuffer(bytes: frame.encoded()))
                    last = frame
                }
                // A stream that ends on an error (a client that fell behind, say) says why.
                if case .error(BelfryCloseReason.detached) = last {
                    try await socket.close(code: WebSocketCloseCode(rawValue: UInt16(BelfryCloseCode.detached)),
                                           reason: BelfryCloseReason.detached)
                } else if case .error(BelfryCloseReason.displaced) = last {
                    try await socket.close(code: WebSocketCloseCode(rawValue: UInt16(BelfryCloseCode.displaced)),
                                           reason: closeReason(BelfryCloseReason.displaced))
                } else if case .error(let message) = last {
                    try await socket.close(code: .tryAgainLater, reason: closeReason(message))
                } else {
                    try await socket.close()
                }
            }
            group.addTask {
                for await message in socket.messages {
                    guard case .binary(let buffer) = message else { continue }
                    let data = buffer.withReadableSpan { span in Data((0..<span.count).map { span[$0] }) }
                    guard let frame = try? StreamFrame(decoding: data) else {
                        try await socket.send(binary: ByteBuffer(bytes: StreamFrame.error("malformed frame").encoded()))
                        continue
                    }
                    if case .clientReply(let reply) = frame {
                        if let registration { clientRequests?.reply(reply, from: registration) }
                        continue
                    }
                    switch StreamGate.check(frame, role: await attachment.role) {
                    case .forward: await attachment.receive(frame)
                    case .refuse(let reply): try await socket.send(binary: ByteBuffer(bytes: reply.encoded()))
                    }
                }
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    /// A WebSocket close reason fits in 123 UTF-8 bytes; a longer one makes `close` throw.
    public static func closeReason(_ text: String) -> String {
        var reason = ""
        for character in text {
            guard reason.utf8.count + String(character).utf8.count <= 123 else { break }
            reason.append(character)
        }
        return reason
    }

    // MARK: - Helpers

    static let replayChunkSize = 64 * 1024

    /// Replay in chunks, `.replayEnd`, then the grid: what every client gets before live frames.
    /// With a `StreamReplayRequest` (checked by `verifyReplay`), a `.replayPosition` comes first,
    /// and with `resume` the replay is cut to what follows `since` when that is all buffered.
    /// The attachment's `replayRestore` (issue 0192) goes in `ReplayPosition.restore` when there
    /// is a position, so the replay's bytes still count from `start`; else in a first `.replay`
    /// frame. A resume that isn't truncated gets none: the client kept its modes. A controller's
    /// `inputProgress` comes last.
    static func openingFrames(for attachment: any TerminalAttachment, replay request: StreamReplayRequest? = nil) -> [StreamFrame] {
        var replay = attachment.replay
        let restore = attachment.replayRestore
        var frames: [StreamFrame] = []
        var leading: Data?
        if let request, let end = attachment.replayEndOffset {
            var position = request.position(buffered: replay.count, end: end)
            if !restore.isEmpty, !request.resume || position.truncated {
                position.restore = String(decoding: restore, as: UTF8.self)
            }
            frames.append(.replayPosition(position))
            replay = replay.suffix(Int(end - position.start))
        } else if !restore.isEmpty {
            leading = restore
        }
        // First so a client sizes its screen before drawing the replay; again after `replayEnd`
        // for clients that read it there.
        frames.append(.geometry(attachment.grid))
        if let leading { frames.append(.replay(leading)) }
        frames += stride(from: 0, to: replay.count, by: replayChunkSize).map { offset in
            let start = replay.startIndex + offset
            return .replay(Data(replay[start..<min(start + replayChunkSize, replay.endIndex)]))
        }
        frames.append(.replayEnd)
        frames.append(.geometry(attachment.grid))
        if let report = attachment.statusReport { frames.append(.status(report)) }
        if let progress = attachment.inputProgress { frames.append(.inputProgress(progress)) }
        return frames
    }

    static func json(_ value: some Encodable, status: HTTPStatus = .ok) throws -> HTTPResponse {
        var headers = HTTPFields()
        headers.append(.contentType, "application/json")
        let data = try BelfryJSON.encoder().encode(value)
        return HTTPResponse(status: status, headers: headers, body: .bytes(ByteBuffer(bytes: data)))
    }

    /// The HTTP response for a provider error or a limit refusal. Never 403 (see the comment inside).
    public static func failure(_ error: any Error) throws -> HTTPResponse {
        if let refusal = error as? BelfryLimitRefusal { return try limitFailure(refusal) }
        if let error = error as? RunStoreError {
            let (status, body) = error.refusal
            return try json(body, status: HTTPStatus(code: status))
        }
        if let error = error as? DocumentStoreError {
            let (status, body) = error.refusal
            return try json(body, status: HTTPStatus(code: status))
        }
        if let refusal = error as? ClientRequestRefusal {
            logger.notice("\(LogText.refused(429, refusal.message), privacy: .public)")
            var response = try json(ErrorBody(error: refusal.message, code: BelfryErrorCode.rateLimited, reason: refusal.reason),
                                    status: HTTPStatus(code: 429))
            response.headers.append(name: "Retry-After", value: "\(refusal.retryAfterSeconds)")
            return response
        }
        if let refusal = error as? ClientRequestCallerRefusal {
            logger.notice("\(LogText.refused(409, refusal.message), privacy: .public)")
            return try json(ErrorBody(error: refusal.message, code: BelfryErrorCode.notInTerminal), status: HTTPStatus(code: 409))
        }
        guard let error = error as? PTYProviderError else {
            logger.error("\(LogText.refused(500, "\(error)"), privacy: .public)")
            return try json(ErrorBody(error: "\(error)", code: BelfryErrorCode.internal), status: HTTPStatus(code: 500))
        }
        let status = status(for: error)
        logger.notice("\(LogText.refused(status, message(for: error)), privacy: .public)")
        return try json(ErrorBody(error: message(for: error), code: code(for: error)), status: HTTPStatus(code: status))
    }

    /// `429` (with `Retry-After` for the rate) or `503`, with the refusal as the JSON body.
    static func limitFailure(_ refusal: BelfryLimitRefusal) throws -> HTTPResponse {
        var response = try json(refusal, status: HTTPStatus(code: refusal.httpStatus))
        if case .rateLimited(let seconds, _) = refusal {
            response.headers.append(name: "Retry-After", value: "\(seconds)")
        }
        return response
    }

    static func status(for error: PTYProviderError) -> Int {
        switch error {
        case .notFound: 404
        // Never 403: over a client-certificate connection, Apple's URL loading reports any 403
        // as NSURLErrorClientCertificateRequired (-1206) and drops the body.
        case .notPermitted, .conflict, .controlled: 409
        case .spawnFailed: 500
        case .invalidRequest: 400
        case .refused(let refusal): refusal.reason == StreamRefusalReason.offsetsUnsupported ? 409 : 400
        }
    }

    static func code(for error: PTYProviderError) -> String {
        switch error {
        case .notFound: BelfryErrorCode.notFound
        case .notPermitted: BelfryErrorCode.notPermitted
        case .conflict: BelfryErrorCode.conflict
        case .controlled: BelfryErrorCode.controlled
        case .spawnFailed: BelfryErrorCode.spawnFailed
        case .invalidRequest: BelfryErrorCode.invalidRequest
        case .refused: BelfryErrorCode.refused
        }
    }

    static func message(for error: PTYProviderError) -> String {
        switch error {
        case .notFound(let id): "no terminal \(id)"
        case .notPermitted(let why): "not permitted: \(why)"
        case .conflict(let why), .spawnFailed(let why), .invalidRequest(let why), .controlled(let why): why
        case .refused(let refusal): refusal.message
        }
    }

    /// Checks what a create request asks for before the provider sees it.
    public static func validate(_ request: CreateTerminalRequest) throws(PTYProviderError) {
        if let problem = TerminalLabels.problem(with: request.labels) { throw .invalidRequest(problem) }
        if let problem = request.clientAndTagsProblem { throw .invalidRequest(problem) }
        if let problem = request.description.flatMap(TerminalDescription.problem(with:)) { throw .invalidRequest(problem) }
        if let problem = request.inputProblem { throw .invalidRequest(problem) }
        if let problem = CreateRequestID.problem(with: request.requestID) { throw .invalidRequest(problem) }
    }

    /// `validate(_:)`, then refuses `input` when `provider` can't type it, so it is never dropped.
    public static func validate(_ request: CreateTerminalRequest, for provider: any PTYProvider) throws(PTYProviderError) {
        try validate(request)
        if request.input != nil, !provider.typesInput { throw .conflict("this server can't type input into a terminal") }
    }

    /// The `GET /v1/terminals` filters in a query (`TerminalFilter`).
    static func terminalFilter(_ query: String) throws(TerminalFilter.FilterError) -> TerminalFilter {
        try TerminalFilter.parse(queryPairs(query))
    }

    /// The `label=key=value` filters in a query, or nil when one is malformed.
    static func labelFilter(_ query: String) -> [String: String]? {
        var filter: [String: String] = [:]
        for (key, value) in queryPairs(query) where key == "label" {
            guard let pair = TerminalLabels.parse(value) else { return nil }
            filter[pair.key] = pair.value
        }
        return filter
    }

    /// Every `key=value` pair in order, repeats kept.
    static func queryPairs(_ query: String) -> [(String, String)] {
        query.split(separator: "&").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard let key = parts.first?.removingPercentEncoding else { return nil }
            return (key, parts.count > 1 ? (parts[1].removingPercentEncoding ?? "") : "")
        }
    }

    /// The pin of the connection's client certificate (the leaf the TLS layer verified), or nil
    /// on a cleartext connection, which is then refused every terminal route and stream.
    public static func connectionPin(_ connection: ConnectionInfo) -> KeyPin? {
        guard let leaf = connection.peerCertificateChain?.first else { return nil }
        return try? KeyPin(certificateDER: Data(leaf))
    }

    /// The X9.63 public key of the connection's client certificate, or nil on cleartext. PIN
    /// pairing binds this key into the PAKE.
    public static func connectionPublicKey(_ connection: ConnectionInfo) -> Data? {
        guard let leaf = connection.peerCertificateChain?.first else { return nil }
        #if canImport(Security)
        guard let certificate = SecCertificateCreateWithData(nil, Data(leaf) as CFData),
              let key = SecCertificateCopyKey(certificate) else { return nil }
        return SecKeyCopyExternalRepresentation(key, nil) as Data?
        #else
        return SelfSignedCertificate.p256PublicKeyBytes(certificateDER: Data(leaf))
        #endif
    }

    /// The HTTP response for a PIN pairing refusal: `PINPairingRefusal`. Never 403.
    static func pinFailure(_ error: any Error) throws -> HTTPResponse {
        guard let error = error as? PINPairingFailure else { return try failure(error) }
        logger.notice("\(LogText.refused(error.httpStatus, "PIN pairing: " + error.message), privacy: .public)")
        var response = try json(error.refusal, status: HTTPStatus(code: error.httpStatus))
        if case .rateLimited(let seconds) = error { response.headers.append(name: "Retry-After", value: "\(seconds)") }
        return response
    }

    static func decode<T: Decodable>(_ request: HTTPRequest) async throws -> T? {
        let body = try await request.body.collect(upTo: 64 * 1024)
        let bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
        return try? BelfryJSON.decoder().decodeUntrusted(T.self, from: Data(bytes))
    }

    static var logger: Logger { BelfryLogging.logger("Server") }

    /// The largest run request: an inline Project or an arrangement, 64 KiB escaped, plus the rest.
    static let maxRunBodyBytes = 6 * ProjectRuns.maxArrangementBytes + 4096

    /// A run request's body, refused unread when it nests deeper than its envelope needs (the
    /// Project and arrangement are strings in it).
    static func runBody<T: Decodable>(_ request: HTTPRequest) async throws -> T {
        let bytes: [UInt8]
        do {
            let body = try await request.body.collect(upTo: maxRunBodyBytes)
            bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
        } catch {
            throw RunStoreError.invalid("request body too large")
        }
        guard !JSONNesting.exceeds(bytes, depth: 3), let decoded = try? BelfryJSON.decoder().decode(T.self, from: Data(bytes)) else {
            throw RunStoreError.invalid("invalid request body")
        }
        return decoded
    }

    /// An end's `membersRevision` query item.
    static func membersRevision(_ request: HTTPRequest) throws -> UInt64 {
        guard let revision = queryItems(request.string(of: request.query))["membersRevision"].flatMap(UInt64.init) else {
            throw RunStoreError.invalid("an end names membersRevision in its query")
        }
        return revision
    }

    /// An end's optional `run` query item (issue 0252).
    static func endRunID(_ request: HTTPRequest) throws -> String? {
        guard let run = queryItems(request.string(of: request.query))["run"] else { return nil }
        guard !run.isEmpty else { throw RunStoreError.invalid("an end's run names a run id") }
        return run
    }

    static func queryItems(_ query: String) -> [String: String] {
        var items: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard let key = parts.first?.removingPercentEncoding else { continue }
            items[key] = parts.count > 1 ? parts[1].removingPercentEncoding : ""
        }
        return items
    }
}

struct WebSocketDataTransport: DataTransport {
    let socket: WebSocket

    func send(_ data: Data) async throws {
        try await socket.send(binary: ByteBuffer(bytes: data))
    }

    func close(code: UInt16, reason: String) async {
        try? await socket.close(code: WebSocketCloseCode(rawValue: code), reason: BelfryServer.closeReason(reason))
    }
}
