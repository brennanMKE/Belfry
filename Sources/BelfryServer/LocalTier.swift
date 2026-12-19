// LocalTier.swift

import BelfryProtocol
import Foundation

/// A provider that can do the local tier's verbatim spawn and signals. Providers that don't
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
    /// Where `open` sends its requests: shared with the servers whose streams may hold the
    /// terminal's controller.
    public let clientRequests: ClientRequests
    public var access: ProcessAccess { ProcessAccess(provider: provider) }

    public init(provider: any PTYProvider, limiter: TerminalLimiter = TerminalLimiter(),
                clientRequests: ClientRequests = ClientRequests()) {
        self.provider = provider
        self.limiter = limiter
        self.clientRequests = clientRequests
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

    public func create(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        guard let local = provider as? any LocalPTYProvider else {
            throw PTYProviderError.conflict("this server can't spawn local processes")
        }
        var request = request
        let purpose = request.purpose ?? .agent
        request.purpose = purpose
        let spawn = request
        return try await limiter.create(purpose, for: client, in: provider) { try await local.createLocal(spawn, for: client) }
    }

    /// A create with the provider's own shell (`POST /v1/terminals` on the local tier).
    public func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        try BelfryServer.validate(request)
        var request = request
        let purpose = request.purpose ?? .agent
        request.purpose = purpose
        let create = request
        return try await limiter.create(purpose, for: client, in: provider) { [provider] in
            try await provider.create(create, for: client)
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
