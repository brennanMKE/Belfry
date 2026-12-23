// ProcessAccess.swift

import BelfryProtocol
import Foundation

/// The rules for per-process secrets and `controllerPolicy: creatorOnly`, and the annotation
/// operations they guard. Streams use `checkControl`; the local tier routes the rest.
///
/// - Attention and status need the process's status or control secret.
/// - Labels need its control secret.
/// - Tags and the description need what controlling it needs (`checkControl`); the device API
///   also checks the device may control it (`Caller.check(.control)`). The description changes
///   only while the process runs.
/// - On a `creatorOnly` process, controller attach, input and signals need the creator: a device
///   creator by its key, a local creator by its client name and the control secret.
/// - Ending a process is not gated here: the server's user may end any process.
///
/// Secrets are compared in constant time and never logged or echoed; a refusal never says
/// which secret was wrong.
public struct ProcessAccess: Sendable {
    public let provider: any PTYProvider

    public init(provider: any PTYProvider) {
        self.provider = provider
    }

    public func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws {
        if let problem = attention.problem { throw PTYProviderError.invalidRequest(problem) }
        try await authorize(id, secret: secret, needs: .status)
        try await provider.annotate(id, .attention(attention))
    }

    /// Nil clears the status.
    public func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {
        if let problem = status?.problem { throw PTYProviderError.invalidRequest(problem) }
        try await authorize(id, secret: secret, needs: .status)
        try await provider.annotate(id, .status(status))
    }

    /// Sets and removes labels; returns the new set.
    @discardableResult
    public func updateLabels(_ id: String, set: [String: String], remove: [String] = [], secret: String?) async throws
        -> [String: String] {
        let terminal = try await BelfryServer.terminal(id, in: provider)
        try await authorize(id, secret: secret, needs: .control)
        var labels = terminal.labels
        for key in remove { labels[key] = nil }
        labels.merge(set) { _, new in new }
        if let problem = TerminalLabels.problem(with: labels) { throw PTYProviderError.invalidRequest(problem) }
        try await provider.annotate(id, .labels(labels))
        return labels
    }

    /// Removes, then adds tags, after `checkControl`; returns the new set (issue 0109).
    @discardableResult
    public func updateTags(_ id: String, add: [String], remove: [String] = [], by client: ClientIdentity, secret: String?)
        async throws -> [String] {
        if let bad = (add + remove).first(where: { !TerminalTags.isValid($0) }) {
            throw PTYProviderError.invalidRequest("tag \(bad.debugDescription) must be 1 to \(TerminalTags.maxBytes) bytes of [a-z0-9._-]")
        }
        let terminal = try await BelfryServer.terminal(id, in: provider)
        try Self.checkControl(terminal, by: client, secret: secret, secrets: await provider.secrets(for: id))
        let tags = TerminalTags.applying(add: add, remove: remove, to: terminal.tags)
        if let problem = TerminalTags.problem(with: tags) { throw PTYProviderError.invalidRequest(problem) }
        if tags != terminal.tags { try await provider.annotate(id, .tags(tags)) }
        return tags
    }

    /// Sets (or with nil clears) the description of a running process, after `checkControl`;
    /// returns the new value (issue 0110).
    @discardableResult
    public func updateDescription(_ id: String, to description: String?, by client: ClientIdentity, secret: String?)
        async throws -> String? {
        if let description, let problem = TerminalDescription.problem(with: description) {
            throw PTYProviderError.invalidRequest(problem)
        }
        let terminal = try await BelfryServer.terminal(id, in: provider)
        try Self.checkControl(terminal, by: client, secret: secret, secrets: await provider.secrets(for: id))
        guard terminal.state == .running else { throw PTYProviderError.conflict("terminal \(id) has exited") }
        if description != terminal.description { try await provider.annotate(id, .description(description)) }
        return description
    }

    /// For controller attach, input and signals.
    public func checkControl(_ id: String, by client: ClientIdentity, secret: String?) async throws(PTYProviderError) {
        let terminal = try await BelfryServer.terminal(id, in: provider)
        try Self.checkControl(terminal, by: client, secret: secret, secrets: await provider.secrets(for: id))
    }

    public static func checkControl(_ terminal: TerminalInfo, by client: ClientIdentity, secret: String?,
                                    secrets: ProcessSecrets?) throws(PTYProviderError) {
        guard terminal.controllerPolicy.restrictsControlToCreator else { return }
        guard client.isCreator(of: terminal) else {
            throw .notPermitted("only the creator of this process may control it")
        }
        if case .device = terminal.creator { return }
        guard let secret, let secrets, secrets.scope(of: secret) == .control else {
            throw .notPermitted("this needs the process's control secret")
        }
    }

    /// Throws `notFound` for an unknown process, `notPermitted` without a secret of the needed scope.
    public func authorize(_ id: String, secret: String?, needs scope: SecretScope) async throws(PTYProviderError) {
        _ = try await heldScope(id, secret: secret, needs: scope)
    }

    /// `authorize`, answering which secret it was.
    public func heldScope(_ id: String, secret: String?, needs scope: SecretScope) async throws(PTYProviderError) -> SecretScope {
        _ = try await BelfryServer.terminal(id, in: provider)
        guard let secret, let secrets = await provider.secrets(for: id), let held = secrets.scope(of: secret),
              held.satisfies(scope) else {
            throw .notPermitted("this needs the process's \(scope.rawValue) secret")
        }
        return held
    }
}
