// UnixSocketLocalTierClient.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import HTTPClient
import HTTPCore
import NetworkTransport
import Synchronization
import WebSockets

/// The transport over a server's local-tier Unix socket. Before anything is sent, the socket's
/// folder must belong to this user and not be writable by others (so no other user can have
/// put the socket there), and each connection's server must run as this user (its kernel peer
/// credentials); otherwise the call fails as `unavailable` and no secret leaves the process.
/// Every request names the caller in `Belfry-Client` and carries a secret only in
/// `Belfry-Secret`.
public struct UnixSocketLocalTierClient: LocalTierClient {
    public let socketPath: String
    public let client: String
    /// The uid the server must run as: this process's. Settable only from tests.
    let serverUID: uid_t

    public init(socketPath: String, client: String) {
        self.init(socketPath: socketPath, client: client, serverUID: getuid())
    }

    init(socketPath: String, client: String, serverUID: uid_t) {
        self.socketPath = socketPath
        self.client = client
        self.serverUID = serverUID
    }

    static let httpConfiguration = HTTPClientConfiguration(connectTimeout: .seconds(10), responseTimeout: .seconds(60),
                                                           readTimeout: .seconds(60))

    public func terminals(labels: [String: String]) async throws -> [TerminalInfo] {
        let query = labels.sorted { $0.key < $1.key }.map { "label=" + Self.escape("\($0.key)=\($0.value)") }
        let path = BelfryPaths.terminals + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
        return try Self.decode(try await send(.get, path))
    }

    public func terminals(_ filter: TerminalFilter) async throws -> [TerminalInfo] {
        let query = filter.queryItems.map { "\($0.name)=" + Self.escape($0.value) }
        let path = BelfryPaths.terminals + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
        return try Self.decode(try await send(.get, path))
    }

    public func updateTags(_ id: String, _ request: TerminalTagsRequest, secret: String?) async throws -> [String] {
        let response: TerminalTagsResponse = try Self.decode(
            try await send(.patch, BelfryLocalPaths.tags(Self.escape(id)), body: request, secret: secret, id: id))
        return response.tags
    }

    public func updateDescription(_ id: String, to description: String?, secret: String?) async throws -> String? {
        let response: TerminalDescriptionResponse = try Self.decode(
            try await send(.patch, BelfryLocalPaths.description(Self.escape(id)), body: TerminalDescriptionRequest(description: description),
                           secret: secret, id: id))
        return response.description
    }

    public func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal {
        try Self.decode(try await send(.post, BelfryLocalPaths.terminals, body: request))
    }

    public func serverInfo() async throws -> ServerInfo {
        try Self.decode(try await send(.get, BelfryPaths.info))
    }

    public func createAsParent(_ request: LocalCreateRequest, secret: String) async throws -> CreatedTerminal {
        let info = try await serverInfo()
        guard info.offers(ServerCapability.localCreateAsParent) else {
            throw LocalTierError.unsupported(ServerCapability.localCreateAsParent)
        }
        var request = request
        request.asParent = true
        return try Self.decode(try await send(.post, BelfryLocalPaths.terminals, body: request, secret: secret))
    }

    public func createBatch(_ request: BatchCreateTerminalsRequest) async throws -> BatchCreateTerminalsResponse {
        let data = try BelfryJSON.encoder().encode(request)
        let http = HTTPClientRequest(method: .post, path: BelfryPaths.terminalsBatch, headers: headers(secret: nil, json: true),
                                     body: .bytes(ByteBuffer(bytes: data)))
        return try Self.decode(try await exchangeResponse(http, id: nil, missingRoute: .unsupported(ServerCapability.terminalsBatch)).0)
    }

    public func terminate(_ id: String) async throws {
        _ = try await send(.delete, BelfryPaths.terminal(Self.escape(id)), id: id)
    }

    public func forget(_ id: String) async throws {
        _ = try await send(.post, BelfryPaths.forget(Self.escape(id)), id: id)
    }

    public func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus] {
        let response: TerminalStatusResponse = try Self.decode(try await send(.post, BelfryPaths.terminalStatus,
                                                                              body: TerminalStatusRequest(ids: ids)))
        return response.terminals
    }

    /// `GET /v1/terminals/{id}` (issue 0097).
    public func terminalStatus(_ id: String) async throws -> TerminalRecordStatus {
        try Self.decode(try await send(.get, BelfryPaths.terminal(Self.escape(id))))
    }

    public func signal(_ id: String, _ signal: Int32, secret: String?) async throws {
        _ = try await send(.post, BelfryLocalPaths.signal(Self.escape(id)), body: LocalSignalRequest(signal: signal),
                           secret: secret, id: id)
    }

    public func releaseControl(_ id: String, secret: String?) async throws {
        _ = try await send(.post, BelfryLocalPaths.release(Self.escape(id)), secret: secret, id: id)
    }

    public func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws {
        _ = try await send(.put, BelfryLocalPaths.attention(Self.escape(id)), body: attention, secret: secret, id: id)
    }

    public func openLink(_ id: String, url: String, secret: String?) async throws -> OpenLinkResponse {
        let data = try BelfryJSON.encoder().encode(OpenLinkRequest(url: url))
        let request = HTTPClientRequest(method: .post, path: BelfryLocalPaths.open(Self.escape(id)),
                                        headers: headers(secret: secret, json: true), body: .bytes(ByteBuffer(bytes: data)))
        return try Self.decode(try await exchangeResponse(request, id: id, missingRoute: .unsupported(ClientRequestToken.open)).0)
    }

    /// The 200 head comes at once and the outcome when the request ends, so the read may take
    /// the whole `wait` past `received`.
    public func clientRequest(_ id: String, _ body: ClientKindRequest, secret: String?) async throws -> ClientKindResponse {
        let data = try BelfryJSON.encoder().encode(body)
        let request = HTTPClientRequest(method: .post, path: BelfryLocalPaths.request(Self.escape(id)),
                                        headers: headers(secret: secret, json: true), body: .bytes(ByteBuffer(bytes: data)))
        let limit = Duration.seconds(10 + body.waitSeconds + 30)
        let configuration = HTTPClientConfiguration(connectTimeout: .seconds(10), responseTimeout: .seconds(60), readTimeout: limit)
        return try Self.decode(try await exchangeResponse(request, id: id, missingRoute: .unsupported(ServerCapability.clientRequests),
                                                          configuration: configuration).0)
    }

    public func controller(_ id: String, secret: String?) async throws -> ClientControllerInfo {
        let request = HTTPClientRequest(method: .get, path: BelfryLocalPaths.controller(Self.escape(id)), headers: headers(secret: secret))
        return try Self.decode(try await exchangeResponse(request, id: id, missingRoute: .unsupported(ServerCapability.clientRequests)).0)
    }

    public func clientRequestState(_ id: String) async throws -> ClientRequestState {
        let request = HTTPClientRequest(method: .get, path: BelfryPaths.requests(Self.escape(id)), headers: headers(secret: nil))
        return try Self.decode(try await exchangeResponse(request, id: id, missingRoute: .unsupported("client request state")).0)
    }

    public func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws {
        _ = try await send(.put, BelfryLocalPaths.status(Self.escape(id)), body: LocalStatusRequest(status: status),
                           secret: secret, id: id)
    }

    public func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] {
        let response: LocalLabelsResponse = try Self.decode(
            try await send(.patch, BelfryLocalPaths.labels(Self.escape(id)), body: request, secret: secret, id: id))
        return response.labels
    }

    public func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult {
        let path = BelfryPaths.output(Self.escape(id)) + "?" + request.query
        let (data, headers) = try await exchangeResponse(HTTPClientRequest(method: .get, path: path, headers: headers(secret: nil)),
                                                         id: id)
        switch request.format {
        case .text:
            return .text(try Self.decode(data))
        case .raw:
            let raw = RawTerminalOutput(id: id, bytes: data) { name in
                var name = name
                return name.withUTF8 { headers.firstIndex(named: $0.span) }.map { headers.string(of: headers[$0].valueView) }
            }
            guard let raw else { throw LocalTierError.failed("unexpected response from the server") }
            return .raw(raw)
        case .unknown:
            throw LocalTierError.failed("unexpected response from the server")
        }
    }

    public func serverStatus() async throws -> BelfryStatusReport {
        try Self.decode(try await send(.get, BelfryLocalPaths.serverStatus))
    }

    public func pairingState(waitingUnlessChangedFrom known: [String]?) async throws -> LocalPairingState {
        let query = known.map { "?wait=1&known=" + $0.map(Self.escape).joined(separator: ",") } ?? ""
        return try Self.decode(try await send(.get, BelfryLocalAdmin.pairing + query))
    }

    public func openPairing(seconds: Int?) async throws -> LocalPairingState {
        try Self.decode(try await send(.post, BelfryLocalAdmin.pairingOpen, body: LocalPairingOpenRequest(seconds: seconds)))
    }

    public func closePairing() async throws {
        _ = try await send(.post, BelfryLocalAdmin.pairingClose)
    }

    public func handoff(_ request: LocalHandoffRequest) async throws -> LocalHandoffResponse {
        try Self.decode(try await send(.post, BelfryLocalAdmin.handoff, body: request))
    }

    public func webSetupCode(renew: Bool) async throws -> LocalWebSetupCode {
        renew ? try Self.decode(try await send(.post, BelfryLocalAdmin.webSetupCodeNew))
            : try Self.decode(try await send(.get, BelfryLocalAdmin.webSetupCode))
    }

    public func terminalLimits() async throws -> LocalTerminalLimits {
        let request = HTTPClientRequest(method: .get, path: BelfryLocalAdmin.limits, headers: headers(secret: nil))
        return try Self.decode(try await exchangeResponse(request, id: nil, missingRoute: .unsupported(BelfryLocalAdmin.limits)).0)
    }

    public func setTerminalLimits(_ request: LocalTerminalLimitsRequest) async throws -> LocalTerminalLimits {
        let data = try BelfryJSON.encoder().encode(request)
        let request = HTTPClientRequest(method: .put, path: BelfryLocalAdmin.limits, headers: headers(secret: nil, json: true),
                                        body: .bytes(ByteBuffer(bytes: data)))
        return try Self.decode(try await exchangeResponse(request, id: nil, missingRoute: .unsupported(BelfryLocalAdmin.limits)).0)
    }

    public func promptAlerts() async throws -> LocalPromptAlerts {
        let request = HTTPClientRequest(method: .get, path: BelfryLocalAdmin.prompts, headers: headers(secret: nil))
        return try Self.decode(try await exchangeResponse(request, id: nil, missingRoute: .unsupported(BelfryLocalAdmin.prompts)).0)
    }

    public func setPromptAlerts(_ request: LocalPromptAlertsRequest) async throws -> LocalPromptAlerts {
        let data = try BelfryJSON.encoder().encode(request)
        let request = HTTPClientRequest(method: .put, path: BelfryLocalAdmin.prompts, headers: headers(secret: nil, json: true),
                                        body: .bytes(ByteBuffer(bytes: data)))
        return try Self.decode(try await exchangeResponse(request, id: nil, missingRoute: .unsupported(BelfryLocalAdmin.prompts)).0)
    }

    public func devices() async throws -> [LocalDevice] {
        try Self.decode(try await send(.get, BelfryLocalAdmin.devices))
    }

    public func setDevicePermissions(_ keyHash: String, _ permissions: [String]) async throws -> LocalDevice {
        try Self.decode(try await send(.put, BelfryLocalAdmin.permissions(Self.escape(keyHash)),
                                       body: LocalDevicePermissionsRequest(permissions: permissions)))
    }

    public func unpairDevice(_ keyHash: String) async throws {
        _ = try await send(.delete, BelfryLocalAdmin.device(Self.escape(keyHash)))
    }

    /// A controller names its stream with a new UUID (issue 0243), so another app of this user
    /// attaching with `ifUncontrolled` can't take control while it holds it. An older server
    /// ignores the name.
    public func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream {
        try await attach(id, role: role, replay: nil, secret: secret, stream: role == .controller ? UUID() : nil)
    }

    public func attachIfUncontrolled(_ id: String, secret: String?) async throws -> any LocalTierStream {
        guard try await serverInfo().capabilities?.contains(ServerCapability.streamIfUncontrolled) == true else {
            throw LocalTierError.unsupported(ServerCapability.streamIfUncontrolled)
        }
        try checkFolder()
        let path = "\(BelfryPaths.stream)?terminal=\(Self.escape(id))&role=\(TerminalRole.controller.rawValue)"
            + "&\(BelfryPaths.ifUncontrolled)=1&\(BelfryPaths.streamName)=\(ControllerStreamName.of(UUID()))"
        return try await SocketStream.open(socketPath: socketPath, path: path, headers: headers(secret: secret),
                                           serverUID: serverUID, id: id, ifUncontrolled: true)
    }

    // MARK: - Documents

    public func documents(_ collection: String) async throws -> DocumentList {
        try await document(.get, BelfryLocalPaths.documents(Self.escape(collection)))
    }

    public func document(_ collection: String, _ id: String) async throws -> Document {
        try await document(.get, BelfryLocalPaths.document(Self.escape(collection), Self.escape(id)))
    }

    public func putDocument(_ collection: String, _ id: String, _ put: LocalDocumentPut) async throws -> DocumentWriteResult {
        try await document(.put, BelfryLocalPaths.document(Self.escape(collection), Self.escape(id)),
                           body: try BelfryJSON.encoder().encode(put))
    }

    public func deleteDocument(_ collection: String, _ id: String, ifRevision: UInt64, writeId: String) async throws -> DocumentWriteResult {
        try await document(.delete, BelfryLocalPaths.document(Self.escape(collection), Self.escape(id))
                           + "?ifRevision=\(ifRevision)&writeId=\(Self.escape(writeId))")
    }

    /// A document route's answer; a refusal with a code as `DocumentRefusal`, a 404 without one
    /// (a server that predates the routes) as unsupported.
    private func document<T: Decodable>(_ method: HTTPMethod, _ path: String, body: Data? = nil) async throws -> T {
        let request = HTTPClientRequest(method: method, path: path, headers: headers(secret: nil, json: body != nil),
                                        body: body.map { .bytes(ByteBuffer(bytes: $0)) } ?? .empty)
        let (code, data, _) = try await rawExchange(request)
        if (200..<300).contains(code) { return try Self.decode(data) }
        if let refusal = try? BelfryJSON.decoder().decode(DocumentRefusal.self, from: data) { throw refusal }
        if code == 404 { throw LocalTierError.unsupported(ServerCapability.documents) }
        let message = (try? BelfryJSON.decoder().decode(ErrorBody.self, from: data))?.error ?? "HTTP \(code)"
        switch code {
        case 409, 429, 503: throw LocalTierError.refused(message)
        case 400, 413: throw LocalTierError.invalid(message)
        default: throw LocalTierError.failed(message)
        }
    }

    // MARK: - Running Projects

    public func runs() async throws -> RunList { try await runCall(.get, BelfryLocalPaths.runs) }

    public func run(_ projectId: String) async throws -> RunStatus {
        try await runCall(.get, BelfryLocalPaths.projectRun(Self.escape(projectId)))
    }

    public func startRun(_ projectId: String, _ request: RunStartRequest) async throws -> RunStartResponse {
        try await runCall(.post, BelfryLocalPaths.projectRun(Self.escape(projectId)), body: try BelfryJSON.encoder().encode(request))
    }

    public func endRun(_ projectId: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse {
        let named = run.map { "&run=\(Self.escape($0))" } ?? ""
        return try await runCall(.delete, BelfryLocalPaths.projectRun(Self.escape(projectId)) + "?membersRevision=\(membersRevision)" + named)
    }

    public func addRunMembers(_ projectId: String, terminals: [String]) async throws -> RunStatus {
        try await runCall(.post, BelfryLocalPaths.runMembers(Self.escape(projectId)),
                          body: try BelfryJSON.encoder().encode(RunMembersRequest(terminals: terminals)))
    }

    public func putRunArrangement(_ projectId: String, _ put: RunArrangementPut) async throws -> RunArrangementResult {
        try await runCall(.put, BelfryLocalPaths.runArrangement(Self.escape(projectId)), body: try BelfryJSON.encoder().encode(put))
    }

    public func restartRunSlot(_ projectId: String, slot: String, _ request: RunRestartRequest) async throws -> RunStatus {
        try await runCall(.post, BelfryLocalPaths.runSlotRestart(Self.escape(projectId), Self.escape(slot)),
                          body: try BelfryJSON.encoder().encode(request))
    }

    public func removeRunSlot(_ projectId: String, slot: String) async throws -> RunStatus {
        try await runCall(.delete, BelfryLocalPaths.runSlot(Self.escape(projectId), Self.escape(slot)))
    }

    /// A run route's answer; a refusal with a code as `RunRefusal`, a 404 without one (a server
    /// that predates the routes) as unsupported.
    private func runCall<T: Decodable>(_ method: HTTPMethod, _ path: String, body: Data? = nil) async throws -> T {
        let request = HTTPClientRequest(method: method, path: path, headers: headers(secret: nil, json: body != nil),
                                        body: body.map { .bytes(ByteBuffer(bytes: $0)) } ?? .empty)
        let (code, data, _) = try await rawExchange(request)
        if (200..<300).contains(code) { return try Self.decode(data) }
        if code != 429, code != 503, let refusal = try? BelfryJSON.decoder().decode(RunRefusal.self, from: data) { throw refusal }
        if code == 404 { throw LocalTierError.unsupported(ServerCapability.projectsRuns) }
        let message = (try? BelfryJSON.decoder().decode(ErrorBody.self, from: data))?.error ?? "HTTP \(code)"
        switch code {
        case 409, 429, 503: throw LocalTierError.refused(message)
        case 400, 413: throw LocalTierError.invalid(message)
        default: throw LocalTierError.failed(message)
        }
    }

    /// With `replay`, the stream's first frame is a `.replayPosition` (`StreamReplayRequest`).
    /// With an `advertisement` (a controller), the server sends this stream the client requests
    /// it lists (issue 0168) as `.clientRequest` frames; answer each with a `.clientReply`.
    public func attach(_ id: String, role: TerminalRole, replay: StreamReplayRequest?, secret: String?,
                       advertisement: ClientAdvertisement = ClientAdvertisement(), stream name: UUID? = nil) async throws -> any LocalTierStream {
        try checkFolder()
        var path = "\(BelfryPaths.stream)?terminal=\(Self.escape(id))&role=\(role.rawValue)"
        if let name { path += "&\(BelfryPaths.streamName)=\(ControllerStreamName.of(name))" }
        for item in replay?.queryItems ?? [] { path += "&\(item.name)=\(item.value)" }
        for item in advertisement.queryItems { path += "&\(item.name)=\(Self.escape(item.value))" }
        return try await SocketStream.open(socketPath: socketPath, path: path, headers: headers(secret: secret),
                                           serverUID: serverUID, id: id)
    }

    // MARK: - Requests

    private func headers(secret: String?, json: Bool = false) -> HTTPFields {
        var headers = HTTPFields()
        headers.append(name: BelfryHeaders.client, value: client)
        if let secret { headers.append(name: BelfryHeaders.secret, value: secret) }
        if json { headers.append(.contentType, "application/json") }
        return headers
    }

    private func send(_ method: HTTPMethod, _ path: String, secret: String? = nil, id: String? = nil) async throws -> Data {
        try await exchange(HTTPClientRequest(method: method, path: path, headers: headers(secret: secret)), id: id)
    }

    private func send(_ method: HTTPMethod, _ path: String, body: some Encodable, secret: String? = nil,
                      id: String? = nil) async throws -> Data {
        let data = try BelfryJSON.encoder().encode(body)
        return try await exchange(HTTPClientRequest(method: method, path: path, headers: headers(secret: secret, json: true),
                                                    body: .bytes(ByteBuffer(bytes: data))), id: id)
    }

    private func exchange(_ request: HTTPClientRequest, id: String?) async throws -> Data {
        try await exchangeResponse(request, id: id).0
    }

    /// `missingRoute` is thrown for a 404 without an `ErrorBody` code: the router's, for a route
    /// this server doesn't have.
    private func exchangeResponse(_ request: HTTPClientRequest, id: String?, missingRoute: LocalTierError? = nil,
                                  configuration: HTTPClientConfiguration = Self.httpConfiguration) async throws -> (Data, HTTPFields) {
        let (code, data, headers) = try await rawExchange(request, configuration: configuration)
        if (200..<300).contains(code) { return (data, headers) }
        let message = (try? BelfryJSON.decoder().decode(ErrorBody.self, from: data))?.error ?? "HTTP \(code)"
        if code == 404, let missingRoute, (try? BelfryJSON.decoder().decode(ErrorBody.self, from: data))?.code == nil {
            throw missingRoute
        }
        switch code {
        case 404: throw id.map { LocalTierError.notFound($0) } ?? LocalTierError.failed(message)
        case 409, 429, 503: throw LocalTierError.refused(Self.refusal(message, data))
        case 400, 413: throw LocalTierError.invalid(message)
        default: throw LocalTierError.failed(message)
        }
    }

    /// The status, body and headers of `request`, whatever the status.
    private func rawExchange(_ request: HTTPClientRequest, configuration: HTTPClientConfiguration = Self.httpConfiguration)
        async throws -> (Int, Data, HTTPFields) {
        try checkFolder()
        let connection: HTTPClientConnection
        do {
            connection = try await HTTPClientConnection.connect(to: .unix(path: socketPath), configuration: configuration)
        } catch {
            throw LocalTierError.unavailable("can't reach \(socketPath): \(Self.describe(error))")
        }
        guard connection.info.peerCredentials?.uid == serverUID else {
            await connection.close()
            throw LocalTierError.unavailable("\(socketPath) is not served by this user")
        }
        let response: HTTPClientResponse
        do {
            response = try await connection.send(request)
        } catch {
            await connection.close()
            throw LocalTierError.unavailable("\(socketPath): \(Self.describe(error))")
        }
        await connection.close()
        return (Int(response.status.code), response.body.withUnsafeReadableBytes { Data($0) }, response.headers)
    }

    /// A limit refusal as one line (`terminal limit reached (agent: 16 of 16)`), else `message`.
    static func refusal(_ message: String, _ data: Data) -> String {
        (try? BelfryJSON.decoder().decode(BelfryLimitRefusal.self, from: data)).map(\.description) ?? message
    }

    /// The socket's folder must be this user's and writable by no one else.
    func checkFolder() throws(LocalTierError) {
        let folder = (socketPath as NSString).deletingLastPathComponent
        var info = stat()
        guard stat(folder.isEmpty ? "." : folder, &info) == 0 else {
            throw .unavailable("can't reach \(socketPath): \(String(cString: strerror(errno)))")
        }
        guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw .unavailable("refusing \(socketPath): its folder must be yours and writable only by you")
        }
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try BelfryJSON.decoder().decode(T.self, from: data)
        } catch {
            throw LocalTierError.failed("unexpected response from the server")
        }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? TransportError, case .failed(let code) = error { return String(cString: strerror(code)) }
        return "\(error)"
    }

    /// Percent-encodes everything but RFC 3986 unreserved characters.
    static func escape(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}

/// A `/v1/stream` WebSocket. Opening waits for the first frame: an `error` frame there (or a
/// close with none) is the server refusing the attach.
final class SocketStream: LocalTierStream, Sendable {
    let frames: AsyncThrowingStream<StreamFrame, any Error>
    private let socket: WebSocket
    private let session: Task<Void, Never>

    private enum Opening: Sendable {
        case open(WebSocket)
        case failed(any Error)
    }

    private init(frames: AsyncThrowingStream<StreamFrame, any Error>, socket: WebSocket, session: Task<Void, Never>) {
        self.frames = frames
        self.socket = socket
        self.session = session
    }

    static let configuration = WebSocketConfiguration(maxFrameSize: 16 * 1024 * 1024, maxMessageSize: 16 * 1024 * 1024)

    static func open(socketPath: String, path: String, headers: HTTPFields, serverUID: uid_t, id: String,
                     ifUncontrolled: Bool = false) async throws
        -> SocketStream {
        let (frames, continuation) = AsyncThrowingStream<StreamFrame, any Error>.makeStream()
        let (opening, report) = AsyncStream<Opening>.makeStream()
        let session = Task {
            do {
                try await WebSocket.connect(to: .unix(path: socketPath), path: path, headers: headers,
                                            configuration: configuration,
                                            httpConfiguration: UnixSocketLocalTierClient.httpConfiguration) { socket in
                    guard socket.connectionInfo.peerCredentials?.uid == serverUID else {
                        report.yield(.failed(LocalTierError.unavailable("\(socketPath) is not served by this user")))
                        return
                    }
                    var opened = false
                    var refusal: String?
                    for await message in socket.messages {
                        guard case .binary(let buffer) = message,
                              let frame = try? StreamFrame(decoding: buffer.withUnsafeReadableBytes { Data($0) }) else { continue }
                        if !opened {
                            if case .refusal = frame { continue }
                            if case .error(let message) = frame {
                                // The close code, not the text, says another client has control.
                                if ifUncontrolled, message != "no terminal \(id)" {
                                    refusal = message
                                    continue
                                }
                                report.yield(.failed(message == "no terminal \(id)" ? LocalTierError.notFound(id) : .refused(message)))
                                return
                            }
                            opened = true
                            report.yield(.open(socket))
                        }
                        continuation.yield(frame)
                    }
                    if !opened {
                        let reason = refusal ?? socket.closeReason
                        if ifUncontrolled, (socket.closeCode?.rawValue).map(Int.init) == Int(BelfryCloseCode.controlled) {
                            report.yield(.failed(LocalTierControlled(message: reason)))
                        } else {
                            report.yield(.failed(LocalTierError.refused(reason.isEmpty ? "the server closed the stream" : reason)))
                        }
                    }
                }
                continuation.finish()
            } catch HTTPClientError.upgradeRefused(let status) {
                report.yield(.failed(status.code == 409 ? LocalTierError.refused("not permitted") : .failed("stream refused: HTTP \(status.code)")))
                continuation.finish()
            } catch {
                report.yield(.failed(LocalTierError.unavailable("can't reach \(socketPath): \(UnixSocketLocalTierClient.describe(error))")))
                continuation.finish(throwing: error)
            }
            report.finish()
        }
        for await outcome in opening {
            switch outcome {
            case .open(let socket): return SocketStream(frames: frames, socket: socket, session: session)
            case .failed(let error):
                await session.value
                throw error
            }
        }
        throw LocalTierError.failed("the stream ended before it opened")
    }

    func send(_ frame: StreamFrame) async throws {
        try await socket.send(binary: ByteBuffer(bytes: frame.encoded()))
    }

    func close() async {
        try? await socket.close()
        await session.value
    }
}
