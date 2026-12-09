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
/// self-declared name; secrets arrive per call and are never logged.
public struct LocalTier: Sendable {
    public let provider: any PTYProvider
    public var access: ProcessAccess { ProcessAccess(provider: provider) }

    public init(provider: any PTYProvider) {
        self.provider = provider
    }

    public func terminals(labels: [String: String] = [:]) async -> [TerminalInfo] {
        await provider.terminals().filter { TerminalLabels.matches($0.labels, labels) }
    }

    public func terminal(_ id: String) async throws(PTYProviderError) -> TerminalInfo {
        try await BelfryServer.terminal(id, in: provider)
    }

    public func create(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        if let problem = request.problem { throw PTYProviderError.invalidRequest(problem) }
        guard let local = provider as? any LocalPTYProvider else {
            throw PTYProviderError.conflict("this server can't spawn local processes")
        }
        return try await local.createLocal(request, for: client)
    }

    public func signal(_ id: String, _ signal: Int32, by client: ClientIdentity, secret: String?) async throws {
        guard (1...31).contains(signal) else { throw PTYProviderError.invalidRequest("signal \(signal) out of range") }
        try await access.checkControl(id, by: client, secret: secret)
        guard let local = provider as? any LocalPTYProvider else {
            throw PTYProviderError.conflict("this server can't send signals")
        }
        try await local.signal(id, signal, by: client)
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

    public func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {
        try await access.setStatus(id, status, secret: secret)
    }

    public func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] {
        try await access.updateLabels(id, set: request.set, remove: request.remove, secret: secret)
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

    /// Attaches after the `creatorOnly` check for a controller. The caller sends
    /// `openingFrames(for:)` before the attachment's live frames.
    public func attach(_ id: String, role: TerminalRole, for client: ClientIdentity, secret: String?) async throws
        -> any TerminalAttachment {
        if role == .controller { try await access.checkControl(id, by: client, secret: secret) }
        return try await provider.attach(id, role: role, for: client)
    }

    /// Replay in chunks, `.replayEnd`, the grid, then the status when set.
    public static func openingFrames(for attachment: any TerminalAttachment) -> [StreamFrame] {
        BelfryServer.openingFrames(for: attachment)
    }
}
