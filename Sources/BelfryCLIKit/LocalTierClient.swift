// LocalTierClient.swift

import BelfryProtocol
import Foundation

/// What the `belfry` CLI needs from a Belfry server's local tier: the `BelfryLocalPaths` routes,
/// the public terminal routes and `/v1/stream`, as the caller's local client. Secrets are passed
/// per call and must travel only in `BelfryHeaders.secret`.
public protocol LocalTierClient: Sendable {
    func terminals(labels: [String: String]) async throws -> [TerminalInfo]
    func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal
    /// `create` with `LocalCreateRequest.asParent` and the caller's terminal's status or control
    /// secret (issue 0208). Throws `LocalTierError.unsupported(ServerCapability.localCreateAsParent)`
    /// before creating anything when the server doesn't list it.
    func createAsParent(_ request: LocalCreateRequest, secret: String) async throws -> CreatedTerminal
    /// `GET /v1/info` on the local tier: the server's capabilities.
    func serverInfo() async throws -> ServerInfo
    /// `POST /v1/terminals/batch` (issue 0185): up to 16 creates with the server's shell for one
    /// token of the create rate. Items without a `purpose` are `agent`; send `interactive` for a
    /// person's shells (a Project's Tabs). Throws `LocalTierError.unsupported` when the server has
    /// no such route.
    func createBatch(_ request: BatchCreateTerminalsRequest) async throws -> BatchCreateTerminalsResponse
    func terminate(_ id: String) async throws
    func forget(_ id: String) async throws
    func signal(_ id: String, _ signal: Int32, secret: String?) async throws
    /// `POST /v1/local/terminals/{id}/release` (issue 0143): ends the controller's stream.
    func releaseControl(_ id: String, secret: String?) async throws
    func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws
    func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws
    /// `POST /v1/local/terminals/{id}/open` (issue 0168). Throws `LocalTierError.unsupported` when
    /// the server has no such route (it lacks `open/1`).
    func openLink(_ id: String, url: String, secret: String?) async throws -> OpenLinkResponse
    /// `POST /v1/local/terminals/{id}/request` (issue 0187): waits for the outcome. Throws
    /// `LocalTierError.unsupported` when the server has no such route.
    func clientRequest(_ id: String, _ request: ClientKindRequest, secret: String?) async throws -> ClientKindResponse
    /// `GET /v1/local/terminals/{id}/controller` (issue 0187). Throws `LocalTierError.unsupported`
    /// when the server has no such route.
    func controller(_ id: String, secret: String?) async throws -> ClientControllerInfo
    /// `GET /v1/terminals/{id}/requests` (issue 0214): no secret. Throws `LocalTierError.unsupported`
    /// when the server has no such route.
    func clientRequestState(_ id: String) async throws -> ClientRequestState
    func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String]
    /// `GET /v1/terminals` with every filter (issue 0109).
    func terminals(_ filter: TerminalFilter) async throws -> [TerminalInfo]
    /// `PATCH /v1/local/terminals/{id}/tags` (issue 0109): the new tag set.
    func updateTags(_ id: String, _ request: TerminalTagsRequest, secret: String?) async throws -> [String]
    /// `PATCH /v1/local/terminals/{id}/description` (issue 0110): nil clears; the new value.
    func updateDescription(_ id: String, to description: String?, secret: String?) async throws -> String?
    /// `GET /v1/terminals/{id}/output`: recent output without attaching.
    func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult
    /// Frames in the order of `/v1/stream`: replay, `replayEnd`, geometry, status if set, live.
    func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream
    /// Attaches as controller only when no other client controls the terminal (issue 0257), else
    /// throws `LocalTierControlled` and leaves that client in control. Throws
    /// `LocalTierError.unsupported(ServerCapability.streamIfUncontrolled)` before attaching when
    /// the server doesn't list it: it would ignore the condition and take control.
    func attachIfUncontrolled(_ id: String, secret: String?) async throws -> any LocalTierStream
    /// `GET /v1/local/status`: what the host serves (issue 0029).
    func serverStatus() async throws -> BelfryStatusReport
    /// The pairing window (`BelfryLocalAdmin`, issue 0024). With `known`, waits until the window
    /// closes or its waiting requests aren't `known` (or the server's wait limit passes).
    func pairingState(waitingUnlessChangedFrom known: [String]?) async throws -> LocalPairingState
    func openPairing(seconds: Int?) async throws -> LocalPairingState
    func closePairing() async throws
    func devices() async throws -> [LocalDevice]
    func setDevicePermissions(_ keyHash: String, _ permissions: [String]) async throws -> LocalDevice
    func unpairDevice(_ keyHash: String) async throws
    /// `GET BelfryLocalAdmin.limits` (issue 0171). Throws `LocalTierError.unsupported` when the
    /// server has no such route.
    func terminalLimits() async throws -> LocalTerminalLimits
    /// `PUT BelfryLocalAdmin.limits`, as the admin client.
    func setTerminalLimits(_ request: LocalTerminalLimitsRequest) async throws -> LocalTerminalLimits
    func promptAlerts() async throws -> LocalPromptAlerts
    func setPromptAlerts(_ request: LocalPromptAlertsRequest) async throws -> LocalPromptAlerts
    /// `POST /v1/local/admin/handoff` (issue 0025): the host execs `request`'s binary in place.
    func handoff(_ request: LocalHandoffRequest) async throws -> LocalHandoffResponse
    /// `BelfryLocalAdmin.webSetupCode`, or with `renew` `webSetupCodeNew` (issue 0035).
    func webSetupCode(renew: Bool) async throws -> LocalWebSetupCode
    /// `POST /v1/terminals/status` (issue 0097): each id's status, in order.
    func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus]
    /// The document store (issue 0182). A refusal with a code throws `DocumentRefusal`; a server
    /// without the routes, `LocalTierError.unsupported(ServerCapability.documents)`.
    func documents(_ collection: String) async throws -> DocumentList
    func document(_ collection: String, _ id: String) async throws -> Document
    func putDocument(_ collection: String, _ id: String, _ put: LocalDocumentPut) async throws -> DocumentWriteResult
    func deleteDocument(_ collection: String, _ id: String, ifRevision: UInt64, writeId: String) async throws -> DocumentWriteResult
    /// Running Projects (issue 0186). A refusal with a code throws `RunRefusal`; a server without
    /// runs throws `LocalTierError.unsupported("projects.runs")` (defaults do the same).
    func runs() async throws -> RunList
    func run(_ projectId: String) async throws -> RunStatus
    func startRun(_ projectId: String, _ request: RunStartRequest) async throws -> RunStartResponse
    /// `run` names the run meant (`ServerCapability.projectsRunsEndNamesRun`); nil ends whichever is live.
    func endRun(_ projectId: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse
    func addRunMembers(_ projectId: String, terminals: [String]) async throws -> RunStatus
    func putRunArrangement(_ projectId: String, _ put: RunArrangementPut) async throws -> RunArrangementResult
    func restartRunSlot(_ projectId: String, slot: String, _ request: RunRestartRequest) async throws -> RunStatus
    func removeRunSlot(_ projectId: String, slot: String) async throws -> RunStatus
}

/// Clients that predate a route answer it as unsupported.
extension LocalTierClient {
    public func serverStatus() async throws -> BelfryStatusReport { throw Self.unsupported }
    public func serverInfo() async throws -> ServerInfo { throw Self.unsupported }
    public func attachIfUncontrolled(_ id: String, secret: String?) async throws -> any LocalTierStream {
        throw LocalTierError.unsupported(ServerCapability.streamIfUncontrolled)
    }
    public func createAsParent(_ request: LocalCreateRequest, secret: String) async throws -> CreatedTerminal {
        throw LocalTierError.unsupported(ServerCapability.localCreateAsParent)
    }
    public func createBatch(_ request: BatchCreateTerminalsRequest) async throws -> BatchCreateTerminalsResponse {
        throw LocalTierError.unsupported(ServerCapability.terminalsBatch)
    }
    public func pairingState(waitingUnlessChangedFrom known: [String]?) async throws -> LocalPairingState { throw Self.unsupported }
    public func openPairing(seconds: Int?) async throws -> LocalPairingState { throw Self.unsupported }
    public func closePairing() async throws { throw Self.unsupported }
    public func devices() async throws -> [LocalDevice] { throw Self.unsupported }
    public func setDevicePermissions(_ keyHash: String, _ permissions: [String]) async throws -> LocalDevice { throw Self.unsupported }
    public func unpairDevice(_ keyHash: String) async throws { throw Self.unsupported }
    public func handoff(_ request: LocalHandoffRequest) async throws -> LocalHandoffResponse { throw Self.unsupported }
    public func terminalLimits() async throws -> LocalTerminalLimits { throw Self.unsupported }
    public func setTerminalLimits(_ request: LocalTerminalLimitsRequest) async throws -> LocalTerminalLimits { throw Self.unsupported }
    public func promptAlerts() async throws -> LocalPromptAlerts { throw Self.unsupported }
    public func setPromptAlerts(_ request: LocalPromptAlertsRequest) async throws -> LocalPromptAlerts { throw Self.unsupported }
    public func webSetupCode(renew: Bool) async throws -> LocalWebSetupCode { throw Self.unsupported }
    public func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus] { throw Self.unsupported }
    public func releaseControl(_ id: String, secret: String?) async throws { throw Self.unsupported }
    public func openLink(_ id: String, url: String, secret: String?) async throws -> OpenLinkResponse {
        throw LocalTierError.unsupported(ClientRequestToken.open)
    }
    public func clientRequest(_ id: String, _ request: ClientKindRequest, secret: String?) async throws -> ClientKindResponse {
        throw LocalTierError.unsupported(ServerCapability.clientRequests)
    }
    public func controller(_ id: String, secret: String?) async throws -> ClientControllerInfo {
        throw LocalTierError.unsupported(ServerCapability.clientRequests)
    }
    public func clientRequestState(_ id: String) async throws -> ClientRequestState {
        throw LocalTierError.unsupported("client request state")
    }
    public func updateTags(_ id: String, _ request: TerminalTagsRequest, secret: String?) async throws -> [String] {
        throw Self.unsupported
    }
    public func documents(_ collection: String) async throws -> DocumentList {
        throw LocalTierError.unsupported(ServerCapability.documents)
    }
    public func document(_ collection: String, _ id: String) async throws -> Document {
        throw LocalTierError.unsupported(ServerCapability.documents)
    }
    public func putDocument(_ collection: String, _ id: String, _ put: LocalDocumentPut) async throws -> DocumentWriteResult {
        throw LocalTierError.unsupported(ServerCapability.documents)
    }
    public func deleteDocument(_ collection: String, _ id: String, ifRevision: UInt64, writeId: String) async throws -> DocumentWriteResult {
        throw LocalTierError.unsupported(ServerCapability.documents)
    }
    public func updateDescription(_ id: String, to description: String?, secret: String?) async throws -> String? {
        throw Self.unsupported
    }
    public func runs() async throws -> RunList { throw LocalTierError.unsupported(ServerCapability.projectsRuns) }
    public func run(_ projectId: String) async throws -> RunStatus { throw LocalTierError.unsupported(ServerCapability.projectsRuns) }
    public func startRun(_ projectId: String, _ request: RunStartRequest) async throws -> RunStartResponse {
        throw LocalTierError.unsupported(ServerCapability.projectsRuns)
    }
    public func endRun(_ projectId: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse {
        throw LocalTierError.unsupported(ServerCapability.projectsRuns)
    }
    public func endRun(_ projectId: String, membersRevision: UInt64) async throws -> RunEndResponse {
        try await endRun(projectId, membersRevision: membersRevision, run: nil)
    }
    public func addRunMembers(_ projectId: String, terminals: [String]) async throws -> RunStatus {
        throw LocalTierError.unsupported(ServerCapability.projectsRuns)
    }
    public func putRunArrangement(_ projectId: String, _ put: RunArrangementPut) async throws -> RunArrangementResult {
        throw LocalTierError.unsupported(ServerCapability.projectsRuns)
    }
    public func restartRunSlot(_ projectId: String, slot: String, _ request: RunRestartRequest) async throws -> RunStatus {
        throw LocalTierError.unsupported(ServerCapability.projectsRuns)
    }
    public func removeRunSlot(_ projectId: String, slot: String) async throws -> RunStatus {
        throw LocalTierError.unsupported(ServerCapability.projectsRuns)
    }

    /// Filters by labels on the server, the rest here.
    public func terminals(_ filter: TerminalFilter) async throws -> [TerminalInfo] {
        try await terminals(labels: filter.labels).filter(filter.matches)
    }

    private static var unsupported: LocalTierError { .failed("this client can't do that") }
}

public protocol LocalTierStream: Sendable {
    var frames: AsyncThrowingStream<StreamFrame, any Error> { get }
    func send(_ frame: StreamFrame) async throws
    func close() async
}

/// `attachIfUncontrolled` found another client controlling the terminal.
public struct LocalTierControlled: Error, Sendable, Equatable {
    public var message: String

    public init(message: String) {
        self.message = message
    }
}

/// Errors a transport reports, mapped from HTTP statuses: 404 `notFound`, 409 `refused`, 400
/// `invalid`.
public enum LocalTierError: Error, Sendable, Equatable {
    case notFound(String)
    case refused(String)
    case invalid(String)
    /// The server can't be reached.
    case unavailable(String)
    case failed(String)
    /// The server has no route for this request: it predates the token named.
    case unsupported(String)

    public var message: String {
        switch self {
        case .notFound(let id): "no terminal \(id)"
        case .unsupported(let token): "the server lacks \(token)"
        case .refused(let why), .invalid(let why), .unavailable(let why), .failed(let why): why
        }
    }
}
