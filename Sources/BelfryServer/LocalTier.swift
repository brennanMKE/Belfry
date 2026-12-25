// LocalTier.swift

import BelfryProtocol
import Foundation

/// The caller of a client request (issue 0187), as the local tier's socket names it: the peer's
/// pid, and its start time read when it connected.
public struct ClientRequestCaller: Sendable, Equatable {
    public var pid: Int32?
    public var startTime: UInt64?

    public init(pid: Int32?, startTime: UInt64? = nil) {
        self.pid = pid
        self.startTime = startTime
    }
}

/// A provider that can do the local tier's argv spawn and signals. Providers that don't
/// adopt it answer those routes with `conflict`.
public protocol LocalPTYProvider: PTYProvider {
    /// Like `create`, but spawns `request.arguments` with exactly `request.environment` (plus
    /// `BelfryEnvironment` names) in `request.workingDirectory`. Never logs argv or env.
    func createLocal(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal
    func signal(_ id: String, _ signal: Int32, by client: ClientIdentity) async throws
    /// The creator's opaque blob, from `LocalCreateRequest.clientMetadata` or a later set.
    /// Throws `notFound` for an unknown id.
    func clientMetadata(for id: String) async throws -> String?
    func setClientMetadata(_ id: String, _ metadata: String?) async throws
}

/// The local tier's operations, checked and applied, for `BelfryLocalServer`'s routes and
/// in-process callers. Every caller is a same-user client identified by its
/// self-declared name; secrets arrive per call and are never logged. Creates count against
/// `limiter` per client name, as `agent` unless the request says otherwise.
public struct LocalTier: Sendable {
    public let provider: any PTYProvider
    public let limiter: TerminalLimiter
    /// Where `open` and `request` send their requests: shared with the servers whose streams may
    /// hold the terminal's controller.
    public let clientRequests: ClientRequests
    /// Reads a process for the caller check of `request` (issue 0187); the kernel's by default.
    public let processFacts: @Sendable (Int32) -> ProcessFacts?
    /// The document store (issue 0182), shared with the device API's `documents/1`; nil answers
    /// the document routes as a server without them.
    public let documents: DocumentStore?
    /// Running Projects (issue 0186), shared with the device API; nil answers the run routes 404.
    public let runs: RunStore?
    /// Creates with a `requestID`, by client name (issue 0226).
    public let createOnce: CreateOnce
    public var access: ProcessAccess { ProcessAccess(provider: provider) }

    public init(provider: any PTYProvider, limiter: TerminalLimiter = TerminalLimiter(),
                clientRequests: ClientRequests = ClientRequests(),
                processFacts: @escaping @Sendable (Int32) -> ProcessFacts? = { ProcessAncestry.facts(of: $0) },
                documents: DocumentStore? = nil, runs: RunStore? = nil, createOnce: CreateOnce = CreateOnce()) {
        self.createOnce = createOnce
        self.runs = runs
        self.provider = provider
        self.limiter = limiter
        self.clientRequests = clientRequests
        self.processFacts = processFacts
        self.documents = documents
    }

    public func terminals(labels: [String: String] = [:]) async -> [TerminalInfo] {
        await terminals(TerminalFilter(labels: labels))
    }

    public func terminals(_ filter: TerminalFilter) async -> [TerminalInfo] {
        await provider.terminals().filter(filter.matches)
    }

    public func terminal(_ id: String) async throws(PTYProviderError) -> TerminalInfo {
        try await BelfryServer.terminal(id, in: provider)
    }

    /// A local spawn. With `asParent` (issue 0208), `secret` and `caller` must name the caller's
    /// own terminal (see `parentCreator`) and the terminal is created as that terminal's device.
    public func create(_ request: LocalCreateRequest, for client: ClientIdentity, secret: String? = nil,
                       caller: ClientRequestCaller? = nil) async throws -> CreatedTerminal {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        guard let local = provider as? any LocalPTYProvider else {
            throw PTYProviderError.conflict("this server can't spawn local processes")
        }
        return try await createOnce.run(caller: client, requestID: request.requestID) { [self] in
            try await spawnLocal(request, with: local, for: client, secret: secret, caller: caller)
        }
    }

    private func spawnLocal(_ request: LocalCreateRequest, with local: any LocalPTYProvider, for client: ClientIdentity,
                             secret: String?, caller: ClientRequestCaller?) async throws -> CreatedTerminal {
        var request = request
        let purpose = request.purpose ?? .agent
        request.purpose = purpose
        request.parent = nil
        var creator = client
        if request.asParent == true {
            let parent = try await parentCreator(for: client, secret: secret, caller: caller)
            creator = parent.identity
            request.parent = parent.id
        }
        let spawn = request
        let identity = creator
        return try await limiter.create(purpose, for: identity, in: provider) { try await local.createLocal(spawn, for: identity) }
    }

    /// The identity an `asParent` create runs as (issue 0208): the device that created the
    /// parent terminal, with the caller's own client name. The parent is the running terminal
    /// whose status or control secret `secret` is, `caller` must be part of it (the check
    /// `request` makes), and its creator must be a device. The caller's name may be neither
    /// `batty` nor the parent's own client: Batty takes a terminal with its Mac's key and client
    /// `batty` for one it opened itself, and other apps do the same with their own names. The
    /// `belfry` CLI claims no terminal by its name, so `belfry` may nest in `belfry` (issue 0223).
    func parentCreator(for client: ClientIdentity, secret: String?, caller: ClientRequestCaller?) async throws
        -> (id: String, identity: ClientIdentity) {
        guard let name = client.localClient, !name.isEmpty else {
            throw PTYProviderError.notPermitted("an as-parent create needs a local client")
        }
        var found: (terminal: TerminalInfo, scope: SecretScope)?
        if let secret {
            for terminal in await provider.terminals() {
                guard let scope = await provider.secrets(for: terminal.id)?.scope(of: secret) else { continue }
                if found == nil { found = (terminal, scope) }
            }
        }
        guard let (parent, scope) = found else {
            throw PTYProviderError.notPermitted("an as-parent create needs its terminal's status or control secret")
        }
        guard parent.state == .running else { throw PTYProviderError.conflict("terminal \(parent.id) has exited") }
        guard let caller, requester(caller, of: parent, secret: scope) != nil else {
            throw ClientRequestCallerRefusal(terminal: parent.id)
        }
        guard case .device(let deviceName, let keyHash) = parent.creator else {
            throw PTYProviderError.conflict("terminal \(parent.id) wasn't created by a paired device, so there is no device to create as")
        }
        if name == Self.battyClient || (name == parent.client && name != Self.cliClient) {
            throw PTYProviderError.invalidRequest(
                "an as-parent terminal names its real caller as its client, not \(name); set BELFRY_CLIENT to this program's own name")
        }
        return (parent.id, ClientIdentity(deviceName: deviceName, keyHash: keyHash, localClient: name))
    }

    /// The client name Batty creates with, which an `asParent` caller may not take.
    static let battyClient = "batty"

    /// The `belfry` CLI's default client name (`belfry-beta` uses it too), which an `asParent`
    /// caller may share with its parent.
    static let cliClient = "belfry"

    /// A create with the provider's own shell (`POST /v1/terminals` on the local tier).
    public func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        try BelfryServer.validate(request, for: provider)
        var request = request
        let purpose = request.purpose ?? .agent
        request.purpose = purpose
        let create = request
        return try await createOnce.run(caller: client, requestID: create.requestID) { [provider, limiter, runs] in
            try await runs?.admit(create)
            let created = try await limiter.create(purpose, for: client, in: provider) {
                try await provider.create(create, for: client)
            }
            try await RunStore.join(created, by: client, in: runs)
            return created
        }
    }

    /// A batch of creates with the provider's shell for one token of the create rate (issue
    /// 0185, `TerminalBatch`). Items without a `purpose` are `agent`, as a single local create is;
    /// a client opening a person's shells (a Project's Tabs) sends `interactive`.
    public func createBatch(_ request: BatchCreateTerminalsRequest, for client: ClientIdentity) async throws
        -> BatchCreateTerminalsResponse {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        return try await createOnce.run(caller: client, requestID: request.requestID) { [provider, limiter, runs] in
            for item in request.terminals { try await runs?.admit(item) }
            let response = try await TerminalBatch.create(request, defaultPurpose: .agent, for: client, provider: provider,
                                                          limiter: limiter)
            for created in response.created { try? await runs?.joined(created, by: client) }
            return response
        }
    }

    /// `client`'s usage of its limits.
    public func usage(for client: ClientIdentity) async -> TerminalUsage {
        await limiter.usage(for: client, in: provider)
    }

    public func signal(_ id: String, _ signal: Int32, by client: ClientIdentity, secret: String?) async throws {
        guard (1...31).contains(signal) else { throw PTYProviderError.invalidRequest("signal \(signal) out of range") }
        try await access.checkControl(id, by: client, secret: secret)
        guard let local = provider as? any LocalPTYProvider else {
            throw PTYProviderError.conflict("this server can't send signals")
        }
        try await local.signal(id, signal, by: client)
    }

    /// Ends the controller's stream with 4003 and leaves the terminal running (issue 0143). The
    /// same check as a signal: any local client, but a `creatorOnly` process needs its creator
    /// with the control secret.
    public func releaseControl(_ id: String, by client: ClientIdentity, secret: String?) async throws {
        try await access.checkControl(id, by: client, secret: secret)
        try await provider.releaseControl(id)
    }

    /// Ending a process is not gated by `creatorOnly`: the server's user may end any process.
    public func terminate(_ id: String, by client: ClientIdentity) async throws {
        try await provider.terminate(id, by: client)
    }

    public func forget(_ id: String, by client: ClientIdentity) async throws {
        try await provider.forget(id, by: client)
    }

    public func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws {
        try await access.setAttention(id, attention, secret: secret)
    }

    /// Asks the client in control of `id` to open `url` (issue 0168): the status or control
    /// secret, a running terminal, and a link `OpenLink` allows. Answers `noClient`,
    /// `unsupported`, `opened`, `declined` or `noAnswer`; throws `ClientRequestRefusal` past the
    /// limits. Logs the scheme and host only.
    public func open(_ id: String, url: String, secret: String?) async throws -> OpenLinkResponse {
        try await access.authorize(id, secret: secret, needs: .status)
        if let problem = OpenLink.problem(with: url) { throw PTYProviderError.invalidRequest(problem) }
        let terminal = try await terminal(id)
        guard terminal.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        return try await clientRequests.open(url, in: id)
    }

    /// Sends a request of a client kind to the client in control of `id` (issue 0187): the status
    /// or control secret, a valid request, a running terminal, and a caller that is part of the
    /// terminal (`ClientRequestCallerRefusal` otherwise). Answers `noClient` or `unsupported` at
    /// once; otherwise returns the call to wait on. Throws `ClientRequestRefusal` past the limits.
    /// Never reads or logs the body.
    public func beginRequest(_ id: String, _ request: ClientKindRequest, secret: String?,
                             caller: ClientRequestCaller) async throws -> ClientKindStart {
        let scope = try await access.heldScope(id, secret: secret, needs: .status)
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        let terminal = try await terminal(id)
        guard terminal.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        guard let requester = requester(caller, of: terminal, secret: scope) else {
            throw ClientRequestCallerRefusal(terminal: id)
        }
        return try await clientRequests.begin(request.kind, body: request.body, wait: .seconds(request.waitSeconds),
                                              requester: requester, in: id)
    }

    /// `beginRequest`, waiting for the outcome; task cancellation withdraws it (`callerGone`).
    public func request(_ id: String, _ request: ClientKindRequest, secret: String?,
                        caller: ClientRequestCaller) async throws -> ClientKindResponse {
        switch try await beginRequest(id, request, secret: secret, caller: caller) {
        case .answered(let response): return response
        case .sent(let call):
            return await withTaskCancellationHandler { await call.outcome() } onCancel: { call.callerGone() }
        }
    }

    /// What the client in control of `id` accepts (issue 0187); the status or control secret.
    public func controller(_ id: String, secret: String?) async throws -> ClientControllerInfo {
        try await access.authorize(id, secret: secret, needs: .status)
        return await clientRequests.controller(of: id)
    }

    /// What became of `id`'s client requests (issue 0214): every process is visible here, so no
    /// secret; `notFound` for an unknown id.
    public func requestState(_ id: String) async throws -> ClientRequestState {
        _ = try await terminal(id)
        return await clientRequests.requestState(of: id)
    }

    /// The requester when `caller` is part of `terminal`: it shares the shell's session or
    /// descends from it (`ProcessAncestry.isPart`), and the shell started by the time the
    /// terminal was created, so its pid wasn't reused.
    func requester(_ caller: ClientRequestCaller, of terminal: TerminalInfo, secret: SecretScope) -> ClientRequester? {
        guard let pid = caller.pid, let shell = terminal.pid, let shellFacts = processFacts(shell),
              shellFacts.startTime <= UInt64(max(0, terminal.createdAt.timeIntervalSince1970 + Self.shellStartSlack) * 1_000_000),
              ProcessAncestry.isPart(pid, startTime: caller.startTime, ofShell: shell, facts: processFacts),
              let facts = processFacts(pid) else { return nil }
        return ClientRequester(pid: pid, name: DisplayText.oneLine(facts.name), secret: secret)
    }

    /// How long after a terminal's `createdAt` its shell may have started.
    static let shellStartSlack: TimeInterval = 10

    public func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {
        try await access.setStatus(id, status, secret: secret)
    }

    public func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] {
        try await access.updateLabels(id, set: request.set, remove: request.remove, secret: secret)
    }

    /// Any local client may tag a process; a `creatorOnly` one needs its creator and control secret.
    public func updateTags(_ id: String, _ request: TerminalTagsRequest, by client: ClientIdentity, secret: String?)
        async throws -> [String] {
        try await access.updateTags(id, add: request.add, remove: request.remove, by: client, secret: secret)
    }

    /// The same rules as tags; running processes only. Nil clears it (issue 0110).
    public func updateDescription(_ id: String, to description: String?, by client: ClientIdentity, secret: String?)
        async throws -> String? {
        try await access.updateDescription(id, to: description, by: client, secret: secret)
    }

    /// The creator's metadata blob; only the creator (by local client name) may read or set it.
    public func metadata(_ id: String, by client: ClientIdentity) async throws -> String? {
        try await checkCreator(id, client)
        return try await localProvider("this server can't keep client metadata").clientMetadata(for: id)
    }

    public func setMetadata(_ id: String, _ metadata: String?, by client: ClientIdentity) async throws {
        if let metadata, metadata.utf8.count > LocalMetadataRequest.maxBytes {
            throw PTYProviderError.invalidRequest("metadata is over \(LocalMetadataRequest.maxBytes) bytes")
        }
        try await checkCreator(id, client)
        try await localProvider("this server can't keep client metadata").setClientMetadata(id, metadata)
    }

    /// After a restart: ends the running processes this local client created that it didn't
    /// claim, and returns their ids. Other clients' processes are never touched.
    public func restoreComplete(claimed: [String], by client: ClientIdentity) async throws -> [String] {
        guard let name = client.localClient else { throw PTYProviderError.notPermitted("restore needs a local client") }
        let claimed = Set(claimed)
        let reaped = await provider.terminals().filter {
            $0.state == .running && $0.creator == .local(client: name) && !claimed.contains($0.id)
        }.map(\.id)
        for id in reaped { try await provider.terminate(id, by: client) }
        return reaped
    }

    private func checkCreator(_ id: String, _ client: ClientIdentity) async throws {
        let terminal = try await BelfryServer.terminal(id, in: provider)
        guard client.isCreator(of: terminal) else { throw PTYProviderError.notPermitted("only the creator may do this") }
    }

    private func localProvider(_ refusal: String) throws -> any LocalPTYProvider {
        guard let local = provider as? any LocalPTYProvider else { throw PTYProviderError.conflict(refusal) }
        return local
    }

    /// Recent output without attaching (`TerminalOutputReader`); every process is visible here.
    public func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult {
        _ = try await terminal(id)
        return try await TerminalOutputReader.read(id, request, from: provider)
    }

    /// Attaches after the `creatorOnly` check for a controller, holding the terminal to the
    /// limiter's `maxObservers` (`PTYProvider.attach(_:role:ifUncontrolled:maxObservers:for:)`). The caller sends
    /// `openingFrames(for:)` before the attachment's live frames. With `ifUncontrolled` (a
    /// controller only), throws `PTYProviderError.controlled` when another client controls it;
    /// `client`'s own control is taken (`PTYProvider.attachIfUncontrolled`). With `replay`, throws
    /// before attaching when the provider doesn't track offsets (`conflict`) or `since` is past the
    /// terminal's output (`invalidRequest`); pass the same `replay` to `openingFrames`.
    public func attach(_ id: String, role: TerminalRole, ifUncontrolled: Bool = false, replay: StreamReplayRequest? = nil,
                       for client: ClientIdentity, secret: String?) async throws -> any TerminalAttachment {
        if ifUncontrolled, role != .controller { throw PTYProviderError.invalidRequest("ifUncontrolled needs role=controller") }
        if role == .controller {
            try await access.checkControl(id, by: client, secret: secret)
        }
        try await BelfryServer.checkReplay(replay, id, provider: provider)
        let attachment = try await provider.attach(id, role: role, ifUncontrolled: ifUncontrolled,
                                                   maxObservers: limiter.limits.maxObservers, for: client)
        do {
            try BelfryServer.verifyReplay(replay, attachment)
        } catch {
            await attachment.detach()
            throw error
        }
        return attachment
    }

    /// Replay in chunks, `.replayEnd`, the grid, then the status when set; with `replay`, a
    /// `.replayPosition` first and the replay cut as `resume` asks.
    public static func openingFrames(for attachment: any TerminalAttachment, replay: StreamReplayRequest? = nil) -> [StreamFrame] {
        BelfryServer.openingFrames(for: attachment, replay: replay)
    }
}
