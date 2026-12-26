// InProcessLocalTierClient.swift

import BelfryCLIKit
import BelfryProtocol
@testable import BelfryServer
import Foundation

/// A `LocalTierClient` that calls a `LocalTier` directly, as one local client: the CLI's
/// transport in the in-process CLI tests (`LocalSocketTests` covers the Unix socket one). Streams carry the same frames, in
/// the same order and with the same gate, as `/v1/stream`. Each completed attach is announced on
/// `attached`, so tests can act once a waiter is listening.
struct InProcessLocalTierClient: LocalTierClient {
    let tier: LocalTier
    let identity: ClientIdentity
    let attached: AsyncStream<String>.Continuation?

    init(tier: LocalTier, client: String, attached: AsyncStream<String>.Continuation? = nil) {
        self.tier = tier
        self.identity = .local(client)
        self.attached = attached
    }

    static func map<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let refusal as BelfryLimitRefusal {
            throw LocalTierError.refused(refusal.description)
        } catch let refusal as ClientRequestRefusal {
            throw LocalTierError.refused(refusal.message)
        } catch let refusal as ClientRequestCallerRefusal {
            throw LocalTierError.refused(refusal.message)
        } catch let error as PTYProviderError {
            switch error {
            case .notFound(let id): throw LocalTierError.notFound(id)
            case .notPermitted(let why): throw LocalTierError.refused("not permitted: \(why)")
            case .conflict(let why), .controlled(let why): throw LocalTierError.refused(why)
            case .invalidRequest(let why): throw LocalTierError.invalid(why)
            case .spawnFailed(let why): throw LocalTierError.failed(why)
            case .refused(let refusal): throw LocalTierError.refused(refusal.message)
            }
        }
    }

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] {
        await tier.terminals(labels: labels)
    }

    func terminals(_ filter: TerminalFilter) async throws -> [TerminalInfo] {
        await tier.terminals(filter)
    }

    func updateTags(_ id: String, _ request: TerminalTagsRequest, secret: String?) async throws -> [String] {
        try await Self.map { try await tier.updateTags(id, request, by: identity, secret: secret) }
    }

    func updateDescription(_ id: String, to description: String?, secret: String?) async throws -> String? {
        try await Self.map { try await tier.updateDescription(id, to: description, by: identity, secret: secret) }
    }

    func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal {
        try await Self.map { try await tier.create(request, for: identity) }
    }

    func serverInfo() async throws -> ServerInfo {
        ServerInfo(name: "test", serverVersion: "0", keyHash: "", capabilities: BelfryServer.features(of: tier.provider))
    }

    /// The caller is this process, as the socket's peer credentials would name it.
    func createAsParent(_ request: LocalCreateRequest, secret: String) async throws -> CreatedTerminal {
        var request = request
        request.asParent = true
        let parentRequest = request
        return try await Self.map {
            try await tier.create(parentRequest, for: identity, secret: secret, caller: ClientRequestCaller(pid: getpid()))
        }
    }

    func createBatch(_ request: BatchCreateTerminalsRequest) async throws -> BatchCreateTerminalsResponse {
        try await Self.map { try await tier.createBatch(request, for: identity) }
    }

    func terminate(_ id: String) async throws {
        try await Self.map { try await tier.terminate(id, by: identity) }
    }

    func forget(_ id: String) async throws {
        try await Self.map { try await tier.forget(id, by: identity) }
    }

    func signal(_ id: String, _ signal: Int32, secret: String?) async throws {
        try await Self.map { try await tier.signal(id, signal, by: identity, secret: secret) }
    }

    func releaseControl(_ id: String, secret: String?) async throws {
        try await Self.map { try await tier.releaseControl(id, by: identity, secret: secret) }
    }

    func openLink(_ id: String, url: String, secret: String?) async throws -> OpenLinkResponse {
        try await Self.map { try await tier.open(id, url: url, secret: secret) }
    }

    /// The caller is this process, as the socket's peer credentials would name it.
    func clientRequest(_ id: String, _ request: ClientKindRequest, secret: String?) async throws -> ClientKindResponse {
        try await Self.map { try await tier.request(id, request, secret: secret, caller: ClientRequestCaller(pid: getpid())) }
    }

    func controller(_ id: String, secret: String?) async throws -> ClientControllerInfo {
        try await Self.map { try await tier.controller(id, secret: secret) }
    }

    func clientRequestState(_ id: String) async throws -> ClientRequestState {
        try await Self.map { try await tier.requestState(id) }
    }

    func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws {
        try await Self.map { try await tier.setAttention(id, attention, secret: secret) }
    }

    func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {
        try await Self.map { try await tier.setStatus(id, status, secret: secret) }
    }

    func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] {
        try await Self.map { try await tier.updateLabels(id, request, secret: secret) }
    }

    func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult {
        try await Self.map { try await tier.output(id, request) }
    }

    func documents(_ collection: String) async throws -> DocumentList {
        try await document { try await $0.list(collection) }
    }

    func document(_ collection: String, _ id: String) async throws -> Document {
        try await document { try await $0.get(collection, id) }
    }

    func putDocument(_ collection: String, _ id: String, _ put: LocalDocumentPut) async throws -> DocumentWriteResult {
        try await document { try await $0.put(put.params(collection: collection, id: id), by: .local(identity.localClient ?? "")) }
    }

    func deleteDocument(_ collection: String, _ id: String, ifRevision: UInt64, writeId: String) async throws -> DocumentWriteResult {
        try await document {
            try await $0.delete(DocumentDeleteParams(collection: collection, id: id, ifRevision: ifRevision, writeId: writeId),
                                by: .local(identity.localClient ?? ""))
        }
    }

    func runs() async throws -> RunList {
        try await run { await $0.list(for: .local(identity)) }
    }

    func run(_ projectId: String) async throws -> RunStatus {
        try await run { try await $0.status(projectId, for: .local(identity)) }
    }

    func startRun(_ projectId: String, _ request: RunStartRequest) async throws -> RunStartResponse {
        try await run { try await $0.start(projectId, request, for: .local(identity)) }
    }

    func endRun(_ projectId: String, membersRevision: UInt64, run runID: String?) async throws -> RunEndResponse {
        try await run { try await $0.end(projectId, membersRevision: membersRevision, run: runID, for: .local(identity)) }
    }

    /// As the run routes answer: a store error as its `RunRefusal`, no store as a server without them.
    private func run<T>(_ body: (RunStore) async throws -> T) async throws -> T {
        guard let runs = tier.runs else { throw LocalTierError.unsupported(ServerCapability.projectsRuns) }
        do {
            return try await body(runs)
        } catch let error as RunStoreError {
            throw error.refusal.body
        }
    }

    /// As the routes answer: a store error as its `DocumentRefusal`, no store as a server without them.
    private func document<T>(_ body: (DocumentStore) async throws -> T) async throws -> T {
        guard let store = tier.documents else { throw LocalTierError.unsupported(ServerCapability.documents) }
        do {
            return try await body(store)
        } catch let error as DocumentStoreError {
            throw error.refusal.body
        }
    }

    func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream {
        let attachment = try await Self.map { try await tier.attach(id, role: role, for: identity, secret: secret) }
        let stream = InProcessStream(attachment: attachment)
        attached?.yield(id)
        return stream
    }

    func attachIfUncontrolled(_ id: String, secret: String?) async throws -> any LocalTierStream {
        guard tier.provider.attachesIfUncontrolled else { throw LocalTierError.unsupported(ServerCapability.streamIfUncontrolled) }
        do {
            return InProcessStream(attachment: try await tier.attach(id, role: .controller, ifUncontrolled: true, for: identity, secret: secret))
        } catch PTYProviderError.controlled(let message) {
            throw LocalTierControlled(message: message)
        } catch {
            return try await Self.map { throw error }
        }
    }
}

final class InProcessStream: LocalTierStream, @unchecked Sendable {
    let attachment: any TerminalAttachment
    let frames: AsyncThrowingStream<StreamFrame, any Error>
    private let continuation: AsyncThrowingStream<StreamFrame, any Error>.Continuation
    private let relay: Task<Void, Never>

    init(attachment: any TerminalAttachment) {
        self.attachment = attachment
        let (frames, continuation) = AsyncThrowingStream<StreamFrame, any Error>.makeStream()
        self.frames = frames
        self.continuation = continuation
        for frame in LocalTier.openingFrames(for: attachment) { continuation.yield(frame) }
        relay = Task {
            for await frame in attachment.frames where StreamGate.isLiveServerFrame(frame) {
                continuation.yield(frame)
            }
            continuation.finish()
        }
    }

    func send(_ frame: StreamFrame) async throws {
        switch StreamGate.check(frame, role: await attachment.role) {
        case .forward: await attachment.receive(frame)
        case .refuse(let reply): continuation.yield(reply)
        }
    }

    func close() async {
        relay.cancel()
        await attachment.detach()
        continuation.finish()
    }
}
