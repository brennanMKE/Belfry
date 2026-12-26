// BelfryClient.swift

#if canImport(Security)
import BelfryIdentity
import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif
import Security
import Synchronization

public enum BelfryClientError: Error, Sendable, Equatable {
    /// A refusal: the status, the body's `error` (for people) and its `code` (a
    /// `BelfryErrorCode`, nil from servers older than issue 0165). Match on `code`, never on
    /// `message`.
    case http(status: Int, message: String, code: String? = nil)
    case invalidResponse
    case protocolMismatch(server: ClosedRange<Int>)
    /// A 401 from a server bound to its owner's account: sign in (`challenge.error` nil or
    /// `invalidToken`) or sign in again (`insufficientUserAuthentication`, within `maxAge`).
    case unauthorized(BelfryAuthChallenge)
    /// A create refused for resources: a terminal limit or the create rate (429), or the server
    /// at capacity (503). Other 429s and 503s stay `http`.
    case limit(BelfryLimitRefusal)

    /// The refusal's `BelfryErrorCode`: the body's `code`, else the one its status implies
    /// (`BelfryErrorCode.fallback(status:)`). Nil for errors that aren't a server's refusal.
    public var code: String? {
        switch self {
        case .http(let status, _, let code): code ?? BelfryErrorCode.fallback(status: status)
        case .unauthorized: BelfryErrorCode.unauthorized
        case .limit(let refusal): refusal.code
        case .invalidResponse, .protocolMismatch: nil
        }
    }
}

/// How recent the sign-in behind a token must be.
public enum BelfryTokenNeed: Sendable, Equatable {
    /// Any valid token: listing, observing, the device's info, pairing.
    case signedIn
    /// A token from a recent sign-in: creating, controlling, ending or forgetting a terminal.
    /// `maxAge` is the server's window in seconds when known (from a challenge, or
    /// `ServerInfo.account`), else nil.
    case recentSignIn(maxAge: Int?)
}

/// Supplies the owner's OpenID Connect token (ID or access token, as the server's audience
/// says) for a request. Signing in is the host app's job; Belfry only attaches the result as
/// `Authorization: Bearer`. Called for every request, so return a cached token while it is valid.
public typealias BelfryTokenProvider = @Sendable (BelfryTokenNeed) async throws -> String

/// Talks to one Belfry server over HTTPS: the server's key must match `serverPin`, and the
/// client presents `identity` as its certificate; nothing else about the certificate is
/// trusted. A base URL that isn't `https` is refused: every request throws
/// `URLError(.appTransportSecurityRequiresSecureConnection)` before anything is sent, since over
/// cleartext nothing would check the pin and the token would go out readable (issue 0125). With `token`, every request but `info()` carries the owner's bearer token, for a
/// server bound to an account; a REST request refused for an old sign-in is retried once with
/// a token for `.recentSignIn(maxAge:)`.
public final class BelfryClient: Sendable {
    public let baseURL: URL
    private let session: URLSession
    private let delegate: PinningDelegate
    private let token: BelfryTokenProvider?
    private let allowsCleartext: Bool
    private let dataSlot = Mutex(DataSlot())

    private struct DataSlot {
        weak var connection: BelfryDataConnection?
        var opening: Task<BelfryDataConnection, any Error>?
    }

    public convenience init(baseURL: URL, serverPin: KeyPin?, identity: SecIdentity?, token: BelfryTokenProvider? = nil) {
        self.init(baseURL: baseURL, serverPin: serverPin, identity: identity, token: token, allowsCleartextForTesting: false)
    }

    /// `allowsCleartextForTesting` lets tests reach a plain-HTTP server; it is never public.
    init(baseURL: URL, serverPin: KeyPin?, identity: SecIdentity?, token: BelfryTokenProvider?, allowsCleartextForTesting: Bool) {
        self.baseURL = baseURL
        self.token = token
        self.allowsCleartext = allowsCleartextForTesting
        let delegate = PinningDelegate(serverPin: serverPin, identity: identity)
        self.delegate = delegate
        self.session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

    /// Presents this Mac's device identity as the client certificate.
    public convenience init(baseURL: URL, serverPin: KeyPin?, identity: DeviceIdentity, token: BelfryTokenProvider? = nil) {
        self.init(baseURL: baseURL, serverPin: serverPin, identity: identity.secIdentity, token: token)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Tasks whose handshake is still recorded; 0 once every call, stream and data connection
    /// has finished opening.
    var recordedHandshakes: Int { delegate.recordedTaskCount }

    public func info() async throws -> ServerInfo {
        let info: ServerInfo = try await send(URLRequest(url: url(BelfryPaths.info)), need: nil)
        guard BelfryProtocolVersion.negotiate(remote: info.protocolRange) != nil else {
            throw BelfryClientError.protocolMismatch(server: info.protocolRange)
        }
        return info
    }

    /// The terminals this device may see: its own, and others' as its permissions allow. With
    /// `labels`, only those carrying every pair; with `tags`, every tag; with `client`, only
    /// those that app created (issue 0109; check `ServerCapability.terminalTags` and
    /// `terminalClient`: an older server ignores those two filters).
    public func terminals(labels: [String: String] = [:], tags: [String] = [], client: String? = nil) async throws
        -> [TerminalInfo] {
        try await terminals(TerminalFilter(labels: labels, tags: tags, client: client))
    }

    /// A terminal whose record this build can't decode (a newer server's) is left out and logged
    /// without its content, so it doesn't hide the others (issue 0163).
    public func terminals(_ filter: TerminalFilter) async throws -> [TerminalInfo] {
        let list: RecordList<TerminalInfo>
        if filter.isEmpty {
            list = try await get(BelfryPaths.terminals)
        } else {
            var components = URLComponents(url: url(BelfryPaths.terminals), resolvingAgainstBaseURL: false)!
            components.percentEncodedQuery = filter.queryItems.map { "\($0.name)=" + Self.queryEncoded($0.value) }
                .joined(separator: "&")
            list = try await send(URLRequest(url: components.url!), need: .signedIn)
        }
        return list.records.compactMap(\.self)
    }

    /// Removes `remove`, then adds `add` to a terminal this device created (`controlOwn`), and
    /// returns its full tag set. Observers get it in a `metadata` frame (issue 0109;
    /// `ServerCapability.terminalTags`).
    public func updateTags(_ id: String, add: [String] = [], remove: [String] = []) async throws -> [String] {
        var urlRequest = URLRequest(url: url(BelfryPaths.tags(id)))
        urlRequest.httpMethod = "PATCH"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try BelfryJSON.encoder().encode(TerminalTagsRequest(add: add, remove: remove))
        let response: TerminalTagsResponse = try await send(urlRequest, need: .recentSignIn(maxAge: nil))
        return response.tags
    }

    /// Sets the description of a running terminal this device created (`controlOwn`), or clears it
    /// with nil, and returns the new value. Observers get it in a `metadata` frame (issue 0110;
    /// `ServerCapability.terminalDescription`: an older server answers 404).
    public func updateDescription(_ id: String, to description: String?) async throws -> String? {
        var urlRequest = URLRequest(url: url(BelfryPaths.description(id)))
        urlRequest.httpMethod = "PATCH"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try BelfryJSON.encoder().encode(TerminalDescriptionRequest(description: description))
        let response: TerminalDescriptionResponse = try await send(urlRequest, need: .recentSignIn(maxAge: nil))
        return response.description
    }

    /// One terminal's status by id (issue 0097; `ServerCapability.terminalStatus`): `running`,
    /// `exited`, `lost` or `unknown`. One this device may not see is `unknown`.
    public func terminalStatus(_ id: String) async throws -> TerminalRecordStatus {
        try await get(BelfryPaths.terminal(id))
    }

    /// Up to `TerminalStatusRequest.maxIDs` terminals' statuses at once, in the order asked. One
    /// whose record this build can't decode (a newer server's) reads as `unknown`, logged
    /// without its content, so it doesn't fail the others (issue 0163).
    public func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus] {
        var urlRequest = URLRequest(url: url(BelfryPaths.terminalStatus))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try BelfryJSON.encoder().encode(TerminalStatusRequest(ids: ids))
        let response: StatusList = try await send(urlRequest, need: .signedIn)
        let records = response.terminals.records
        guard records.count == ids.count else { return records.compactMap(\.self) }
        return zip(ids, records).map { id, record in record ?? .unknown(id) }
    }

    private struct StatusList: Decodable {
        var terminals: RecordList<TerminalRecordStatus>
    }

    /// This device as the server knows it, with the permissions the server's user gave it.
    public func device() async throws -> DeviceInfo {
        try await get(BelfryPaths.device)
    }

    /// Creates a terminal. The result reads like its `TerminalInfo` and carries the process's
    /// secrets, which only the creator ever gets, and the device's usage after it. Throws
    /// `BelfryClientError.limit` when a limit refuses it.
    public func create(_ request: CreateTerminalRequest) async throws -> CreatedTerminal {
        var urlRequest = URLRequest(url: url(BelfryPaths.terminals))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try BelfryJSON.encoder().encode(request)
        return try await send(urlRequest, need: .recentSignIn(maxAge: nil))
    }

    /// Creates up to 16 terminals for one token of the create rate (issue 0185): each item's
    /// result in request order, with the device's usage after the batch. Nothing is rolled back
    /// when an item fails. Throws `BelfryClientError.limit` when the rate refuses the whole batch.
    /// Needs `ServerCapability.terminalsBatch`; an older server answers 404. A `requestID` makes the
    /// whole batch safe to repeat (`BatchCreateTerminalsRequest.requestID`, issue 0226).
    public func createBatch(_ requests: [CreateTerminalRequest], requestID: String? = nil) async throws
        -> BatchCreateTerminalsResponse {
        var urlRequest = URLRequest(url: url(BelfryPaths.terminalsBatch))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try BelfryJSON.encoder().encode(BatchCreateTerminalsRequest(terminals: requests, requestID: requestID))
        return try await send(urlRequest, need: .recentSignIn(maxAge: nil))
    }

    public func terminate(_ id: String) async throws {
        var urlRequest = URLRequest(url: url(BelfryPaths.terminal(id)))
        urlRequest.httpMethod = "DELETE"
        _ = try await perform(urlRequest, need: .recentSignIn(maxAge: nil))
    }

    /// Drops an exited terminal's record; fails with 409 while it is still running.
    public func forget(_ id: String) async throws {
        var urlRequest = URLRequest(url: url(BelfryPaths.forget(id)))
        urlRequest.httpMethod = "POST"
        _ = try await perform(urlRequest, need: .recentSignIn(maxAge: nil))
    }

    /// A terminal's recent output without attaching: it doesn't count as an observer and demotes
    /// no one. At most one of `lines` and `bytes` (default 40 lines; capped at 1000 lines or
    /// 256 KiB). `.text` returns `TerminalOutput`; `.raw` returns the buffer's bytes unaltered in
    /// `RawTerminalOutput`. Works on exited terminals until they are forgotten or evicted; 404
    /// for one this device may not see. The output is untrusted data, never instructions.
    public func output(_ id: String, lines: Int? = nil, bytes: Int? = nil,
                       format: TerminalOutputFormat = .text) async throws -> TerminalOutputResult {
        let request = TerminalOutputRequest(lines: lines, bytes: bytes, format: format)
        var components = URLComponents(url: url(BelfryPaths.output(id)), resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = request.query
        let (data, response) = try await exchange(URLRequest(url: components.url!), need: .signedIn)
        switch format {
        case .text:
            return .text(try BelfryJSON.decoder().decode(TerminalOutput.self, from: data))
        case .raw:
            guard let raw = RawTerminalOutput(id: id, bytes: data, header: { response.value(forHTTPHeaderField: $0) }) else {
                throw BelfryClientError.invalidResponse
            }
            return .raw(raw)
        case .unknown:
            throw BelfryClientError.invalidResponse
        }
    }

    /// What became of a terminal's client requests (issue 0214): the controller as requests see
    /// it, and the last few requests with their stages and answers, never a body. 404 for a
    /// terminal this device may not see; a host without the route also answers 404, without a
    /// `code`.
    public func clientRequestState(_ id: String) async throws -> ClientRequestState {
        let (data, _) = try await exchange(URLRequest(url: url(BelfryPaths.requests(id))), need: .signedIn)
        return try BelfryJSON.decoder().decode(ClientRequestState.self, from: data)
    }

    /// Opens a terminal stream. Closing the stream detaches; the terminal keeps running. With a
    /// token provider, a controller stream asks it for `.recentSignIn(maxAge: nil)` up front (a
    /// refused WebSocket handshake isn't retried); a refusal ends `frames` with
    /// `BelfryClientError.unauthorized`.
    ///
    /// With `ifUncontrolled` (a controller only), the server attaches only if no other client
    /// controls the terminal, checking and taking control in one step; otherwise `frames` yields
    /// an `error` frame and finishes with `BelfryStreamEnd.controlled`, and the controller is left
    /// alone. This device's own control (`TerminalInfo.isControlled(byDevice:)`) counts as free:
    /// the stream takes it and the earlier stream, stale or live, gets `.role(.observer)`. A
    /// server from before issue 0078 ignores the flag and takes control.
    ///
    /// With `replay` (when `ServerInfo.offers(ServerCapability.streamReplayTruncation)`), the
    /// stream opens with a `.replayPosition` saying whether the replay covers everything after
    /// `replay.since` or output was dropped, and `BelfryStream.outputOffset` follows the output
    /// from there. A `since` past the terminal's output is refused (`error` frame, then
    /// `BelfryStreamEnd.policy`). A server without the capability ignores it.
    ///
    /// With `advertisement` (a controller; issue 0168), the stream lists the client-request tokens
    /// it accepts (`accept=open/1`) and its own name and version (`app=`): the server then sends it
    /// `.clientRequest` frames for those tokens while it controls the terminal, and it answers each
    /// with `send(.clientReply(...))`. Check the link again with `OpenLink.isAllowed` before opening it.
    ///
    /// With `stream` (a controller; issue 0243, `ServerCapability.streamControllerStream`), the
    /// stream names itself: the server shows the name as `TerminalInfo.controllerStream` and in
    /// `.control` frames while it controls. With `ifUncontrolled` too, control held by another
    /// named stream of this device is refused like another client's, unless `replaces` names
    /// that stream (or `stream` is its name). `replaces` needs `stream`. A server without the
    /// capability ignores both.
    public func stream(_ id: String, role: TerminalRole, ifUncontrolled: Bool = false,
                       replay: StreamReplayRequest? = nil, advertisement: ClientAdvertisement? = nil,
                       stream name: UUID? = nil, replaces: UUID? = nil) -> BelfryStream {
        var components = URLComponents(url: url(BelfryPaths.stream), resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme?.lowercased() == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "terminal", value: id), URLQueryItem(name: "role", value: role.rawValue)]
        if ifUncontrolled { components.queryItems?.append(URLQueryItem(name: BelfryPaths.ifUncontrolled, value: "1")) }
        if let name { components.queryItems?.append(URLQueryItem(name: BelfryPaths.streamName, value: ControllerStreamName.of(name))) }
        if let replaces { components.queryItems?.append(URLQueryItem(name: BelfryPaths.replaces, value: ControllerStreamName.of(replaces))) }
        for item in replay?.queryItems ?? [] { components.queryItems?.append(URLQueryItem(name: item.name, value: item.value)) }
        for item in advertisement?.queryItems ?? [] { components.queryItems?.append(URLQueryItem(name: item.name, value: item.value)) }
        let url = components.url!
        let session = self.session, token = self.token, secure = requireSecure
        return BelfryStream(handshakes: delegate) {
            try secure()
            var request = URLRequest(url: url)
            if let token {
                let need: BelfryTokenNeed = role == .controller ? .recentSignIn(maxAge: nil) : .signedIn
                request.setValue("Bearer \(try await token(need))", forHTTPHeaderField: "Authorization")
            }
            return session.webSocketTask(with: request)
        }
    }

    /// This client's data connection (`/v1/connect`), opened on demand: the live one if there is
    /// one, else a new one that concurrent callers share. Held weakly, so it closes once nothing
    /// (no caller, no subscription) holds it. Throws `BelfryDataError.disconnected` when the
    /// server closes it before `hello` (1008 for a device that isn't paired or has too many data
    /// connections, 1013 during a hand-off), `BelfryClientError.unauthorized` when a server bound
    /// to an account refuses the token, `BelfryDeviceRefused` when the TLS handshake refuses this
    /// device (most likely unpaired; issue 0225).
    public func dataConnection() async throws -> BelfryDataConnection {
        let opening: Task<BelfryDataConnection, any Error> = dataSlot.withLock { slot in
            if let connection = slot.connection, connection.end == nil { return Task { connection } }
            if let opening = slot.opening { return opening }
            let opening = Task {
                do {
                    let connection = try await self.openDataConnection()
                    self.dataSlot.withLock {
                        $0.connection = connection
                        $0.opening = nil
                    }
                    return connection
                } catch {
                    self.dataSlot.withLock { $0.opening = nil }
                    throw error
                }
            }
            slot.opening = opening
            return opening
        }
        return try await opening.value
    }

    /// Opens a new data connection and waits for the server's `hello`; see `dataConnection()`.
    public func openDataConnection() async throws -> BelfryDataConnection {
        try requireSecure()
        var components = URLComponents(url: url(DataConnectionProtocol.path), resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme?.lowercased() == "https" ? "wss" : "ws"
        var request = URLRequest(url: components.url!)
        if let token {
            request.setValue("Bearer \(try await token(.signedIn))", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: request)
        let socket = URLSessionDataSocket(task: task)
        let core = DataConnectionCore(socket: socket)
        let hello: DataHello
        do {
            hello = try await core.start()
        } catch {
            if let failure = socket.failure, let refused = delegate.refusal(after: failure, task: task) { throw refused }
            delegate.forget(task)
            throw error
        }
        delegate.forget(task)
        return BelfryDataConnection(hello: hello, core: core, owner: self)
    }

    // MARK: - Running Projects (issue 0186)

    /// Every run this device may see (`ServerCapability.projectsRuns`). Refusals of the run
    /// calls throw `RunRefusal` (with `code`, `reason`, `revision` and `terminals`); a server
    /// without runs answers 404 with no code, thrown as `BelfryClientError.http`.
    public func runs() async throws -> RunList {
        try await runCall(BelfryPaths.runs, method: "GET")
    }

    public func run(_ projectId: String) async throws -> RunStatus {
        try await runCall(BelfryPaths.projectRun(projectId), method: "GET")
    }

    /// Starts the Project's run, or returns the live one with `started: false`.
    public func startRun(_ projectId: String, _ request: RunStartRequest) async throws -> RunStartResponse {
        try await runCall(BelfryPaths.projectRun(projectId), method: "POST", body: request)
    }

    /// Ends the Project's run. `run`, with `ServerCapability.projectsRunsEndNamesRun`, is the id
    /// of the run meant: when the Project's run is another one, nothing ends (`otherRun`).
    public func endRun(_ projectId: String, membersRevision: UInt64, run: String? = nil) async throws -> RunEndResponse {
        let named = run.map { "&run=\(Self.queryEncoded($0))" } ?? ""
        return try await runCall(BelfryPaths.projectRun(projectId) + "?membersRevision=\(membersRevision)" + named, method: "DELETE")
    }

    public func addRunMembers(_ projectId: String, terminals: [String]) async throws -> RunStatus {
        try await runCall(BelfryPaths.runMembers(projectId), method: "POST", body: RunMembersRequest(terminals: terminals))
    }

    public func putRunArrangement(_ projectId: String, _ put: RunArrangementPut) async throws -> RunArrangementResult {
        try await runCall(BelfryPaths.runArrangement(projectId), method: "PUT", body: put)
    }

    public func restartRunSlot(_ projectId: String, slot: String, _ request: RunRestartRequest = RunRestartRequest()) async throws
        -> RunStatus {
        try await runCall(BelfryPaths.runSlotRestart(projectId, slot), method: "POST", body: request)
    }

    public func removeRunSlot(_ projectId: String, slot: String) async throws -> RunStatus {
        try await runCall(BelfryPaths.runSlot(projectId, slot), method: "DELETE")
    }

    private struct NoBody: Encodable {}

    private func runCall<T: Decodable>(_ path: String, method: String, body: (some Encodable)? = NoBody?.none) async throws -> T {
        var components = URLComponents(url: url(path.components(separatedBy: "?")[0]), resolvingAgainstBaseURL: false)!
        if let query = path.split(separator: "?", maxSplits: 1).dropFirst().first { components.percentEncodedQuery = String(query) }
        var urlRequest = URLRequest(url: components.url!)
        urlRequest.httpMethod = method
        if let body {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try BelfryJSON.encoder().encode(body)
        }
        let need: BelfryTokenNeed = method == "GET" ? .signedIn : .recentSignIn(maxAge: nil)
        return try BelfryJSON.decoder().decode(T.self, from: try await exchange(urlRequest, need: need, runRefusals: true).0)
    }

    // MARK: - Helpers

    private func url(_ path: String) -> URL {
        baseURL.appending(path: path)
    }

    private var requireSecure: @Sendable () throws -> Void {
        let refuses = baseURL.scheme?.lowercased() != "https" && !allowsCleartext
        return {
            if refuses { throw URLError(.appTransportSecurityRequiresSecureConnection) }
        }
    }

    private static func queryEncoded(_ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try await send(URLRequest(url: url(path)), need: .signedIn)
    }

    private func send<T: Decodable>(_ request: URLRequest, need: BelfryTokenNeed?) async throws -> T {
        try BelfryJSON.decoder().decode(T.self, from: try await perform(request, need: need))
    }

    /// Sends `request` with a token for `need` (none when nil), retrying once with a fresh
    /// sign-in when the server says the one behind the token is too old.
    private func perform(_ request: URLRequest, need: BelfryTokenNeed?) async throws -> Data {
        try await exchange(request, need: need).0
    }

    private func exchange(_ request: URLRequest, need: BelfryTokenNeed?, runRefusals: Bool = false) async throws -> (Data, HTTPURLResponse) {
        try requireSecure()
        var request = request
        if let token, let need {
            request.setValue("Bearer \(try await token(need))", forHTTPHeaderField: "Authorization")
        }
        var (data, response) = try await load(request)
        if let token, need != nil, let challenge = Self.challenge(response),
           challenge.error == .insufficientUserAuthentication {
            request.setValue("Bearer \(try await token(.recentSignIn(maxAge: challenge.maxAge)))",
                             forHTTPHeaderField: "Authorization")
            (data, response) = try await load(request)
        }
        if runRefusals, let http = response as? HTTPURLResponse, ![200, 201, 204, 401, 429, 503].contains(http.statusCode), http.statusCode >= 400,
           let refusal = try? BelfryJSON.decoder().decode(RunRefusal.self, from: data) {
            throw refusal
        }
        try Self.check(data, response)
        guard let http = response as? HTTPURLResponse else { throw BelfryClientError.invalidResponse }
        return (data, http)
    }

    /// `session.data(for:)`, throwing `BelfryDeviceRefused` for a refusal at the handshake.
    private func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let created = CreatedTask()
        do {
            let result = try await session.data(for: request, delegate: created)
            if let task = created.task { delegate.forget(task) }
            return result
        } catch {
            if let task = created.task, let refused = delegate.refusal(after: error, task: task) { throw refused }
            if let task = created.task { delegate.forget(task) }
            throw error
        }
    }

    static func challenge(_ response: URLResponse?) -> BelfryAuthChallenge? {
        guard let http = response as? HTTPURLResponse, http.statusCode == 401 else { return nil }
        return http.value(forHTTPHeaderField: "WWW-Authenticate").flatMap(BelfryAuthChallenge.init(headerValue:))
            ?? BelfryAuthChallenge()
    }

    static func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw BelfryClientError.invalidResponse }
        if let challenge = challenge(http) { throw BelfryClientError.unauthorized(challenge) }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 429 || http.statusCode == 503,
               let refusal = try? BelfryJSON.decoder().decode(BelfryLimitRefusal.self, from: data) {
                throw BelfryClientError.limit(refusal)
            }
            let body = try? BelfryJSON.decoder().decode(ErrorBody.self, from: data)
            throw BelfryClientError.http(status: http.statusCode, message: body?.error ?? "", code: body?.code)
        }
    }
}

/// A JSON array decoded one record at a time: a record that fails to decode is nil, and the
/// failure is logged with the record's field and the type only, never content (issue 0163).
struct RecordList<Record: Decodable>: Decodable {
    var records: [Record?]

    private struct Skip: Decodable {
        init(from decoder: any Decoder) throws {}
    }

    private static var logger: Logger { BelfryLogging.logger("Client") }

    init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var records: [Record?] = []
        while !container.isAtEnd {
            do {
                records.append(try container.decode(Record.self))
            } catch {
                _ = try container.decode(Skip.self)
                records.append(nil)
                let summary = Self.summary(of: error, below: decoder.codingPath.count + 1)
                Self.logger.notice("skipped a \(String(describing: Record.self), privacy: .public) record: \(summary, privacy: .public)")
            }
        }
        self.records = records
    }

    /// Which of the record's own fields failed and how, without any value from it. Only the
    /// field (the key `depth` deep in the coding path) is named: keys below it can be content
    /// (a label's key, say).
    static func summary(of error: any Error, below depth: Int) -> String {
        guard let error = error as? DecodingError else { return "not decodable" }
        func field(_ context: DecodingError.Context, missing: (any CodingKey)? = nil) -> String {
            let keys = context.codingPath + (missing.map { [$0] } ?? [])
            guard keys.count > depth else { return "the record" }
            return keys[depth].intValue == nil ? keys[depth].stringValue : "the record"
        }
        switch error {
        case .typeMismatch(let type, let context): return "\(field(context)) isn't a \(type)"
        case .valueNotFound(let type, let context): return "\(field(context)) has no \(type)"
        case .keyNotFound(let key, let context): return "\(field(context, missing: key)) is missing"
        case .dataCorrupted(let context): return "\(field(context)) has an invalid value"
        @unknown default: return "not decodable"
        }
    }
}

/// How the server closed a terminal stream. `BelfryStream.frames` finishes by throwing it when
/// the server closed the stream with a code other than 1000.
public enum BelfryStreamEnd: Error, Sendable, Equatable {
    /// The device's permissions changed while it stayed paired (4001,
    /// `BelfryCloseCode.permissionsChanged`). Open the stream again; it is checked against the new
    /// permissions.
    case permissionsChanged(reason: String)
    /// Refused or dropped by policy (1008): not permitted, unpaired, or the account owner
    /// changed. Don't open it again until that changes.
    case policy(reason: String)
    /// The server is restarting, or this client fell behind (1013). Open it again.
    case tryAgainLater(reason: String)
    /// Opened with `ifUncontrolled` while another device controls the terminal (4002,
    /// `BelfryCloseCode.controlled`): not attached, and the controller kept control. Open it
    /// as an observer, or as a controller without `ifUncontrolled` to take control.
    case controlled(reason: String)
    /// Any other close code, among them 4003 (`BelfryCloseCode.detached`) and 4004
    /// (`BelfryCloseCode.displaced`); neither reconnects.
    case closed(code: Int, reason: String)

    /// Whether to open the stream again.
    public var shouldReconnect: Bool {
        switch self {
        case .permissionsChanged, .tryAgainLater: true
        case .policy, .controlled, .closed: false
        }
    }

    /// The end for a close with `code` and `reason` (through `BelfryCloseCode.decode`), or nil for
    /// a normal close, none, or a dropped connection (whose URLSession error is thrown instead).
    init?(closeCode: Int, closeReason: Data?) {
        if closeCode == 0, closeReason == nil { return nil }
        let (code, text) = BelfryCloseCode.decode(code: closeCode, reason: closeReason)
        switch code {
        case BelfryCloseCode.normal, 0, 1005, 1006: return nil
        case BelfryCloseCode.permissionsChanged: self = .permissionsChanged(reason: text)
        case BelfryCloseCode.policy: self = .policy(reason: text)
        case BelfryCloseCode.tryAgainLater: self = .tryAgainLater(reason: text)
        case BelfryCloseCode.controlled: self = .controlled(reason: text)
        default: self = .closed(code: code, reason: text)
        }
    }
}

/// What `BelfryStream.ping()` throws once `close()` has been called on the stream, for a ping that
/// was open then and for every later one.
public struct BelfryStreamClosed: Error, Sendable, Equatable {
    public init() {}
}

/// A live terminal stream over a WebSocket. `frames` finishes by throwing `BelfryStreamEnd`
/// when the server closes the stream with a code, so a client can tell a permissions change
/// (reopen) from a policy close (don't), and with `BelfryDeviceRefused` when the TLS handshake
/// refuses this device (issue 0225).
public final class BelfryStream: Sendable {
    private let ready: Task<URLSessionWebSocketTask, any Error>
    private let cursor: OSAllocatedUnfairLock<StreamOutputCursor>
    let pings: PingWaiters
    public let frames: AsyncThrowingStream<StreamFrame, any Error>

    /// The `.replayPosition` this stream opened with; nil until it arrives, and always without
    /// `replay` in `BelfryClient.stream`.
    public var replayPosition: ReplayPosition? { cursor.withLock { $0.replayPosition } }

    /// The output offset just past the last `.replay` or `.output` byte yielded by `frames`
    /// (`StreamOutputCursor`), or nil before a `.replayPosition`. Once `frames` has finished, it
    /// is the `since` to reattach with.
    public var outputOffset: UInt64? { cursor.withLock { $0.offset } }

    /// `open` makes the task (after fetching a token, say); it is resumed here. `handshakes`
    /// turns a refusal at the handshake into `BelfryDeviceRefused`.
    init(handshakes: PinningDelegate? = nil, open: @escaping @Sendable () async throws -> URLSessionWebSocketTask) {
        let ready = Task {
            let task = try await open()
            task.resume()
            return task
        }
        self.ready = ready
        let cursor = OSAllocatedUnfairLock(initialState: StreamOutputCursor())
        self.cursor = cursor
        let pings = PingWaiters()
        self.pings = pings
        self.frames = AsyncThrowingStream { continuation in
            let receiver = Task {
                var task: URLSessionWebSocketTask?
                do {
                    task = try await ready.value
                    while !Task.isCancelled, let task {
                        switch try await task.receive() {
                        case .data(let data):
                            guard let frame = BelfryStream.frame(decoding: data) else { continue }
                            cursor.withLock { $0.track(frame) }
                            continuation.yield(frame)
                        case .string: continue
                        @unknown default: continue
                        }
                    }
                } catch {
                    let end: any Error = if let challenge = BelfryClient.challenge(task?.response) {
                        BelfryClientError.unauthorized(challenge)
                    } else if let task, let end = BelfryStreamEnd(closeCode: task.closeCode.rawValue, closeReason: task.closeReason) {
                        end
                    } else if let task, let refused = handshakes?.refusal(after: error, task: task) {
                        refused
                    } else {
                        error
                    }
                    if let task { handshakes?.forget(task) }
                    pings.end(end)
                    continuation.finish(throwing: end)
                    return
                }
                if let task { handshakes?.forget(task) }
            }
            continuation.onTermination = { _ in receiver.cancel() }
        }
    }

    private static var logger: Logger { BelfryLogging.logger("Stream") }

    /// The frame in `data`, or nil for one to skip: a kind added after this build, or one whose
    /// payload this build can't read (a newer server's field or role). Skipping is the protocol's
    /// rule (must-ignore), so the stream goes on. Only the frame type is logged, never content.
    static func frame(decoding data: Data) -> StreamFrame? {
        do {
            return try StreamFrame(decoding: data)
        } catch {
            switch error {
            case .unknownType(let type):
                logger.info("skipped a stream frame of unknown type \(type, privacy: .public)")
            case .malformed(let type):
                logger.notice("skipped a stream frame of type \(type, privacy: .public) that didn't decode")
            case .empty:
                logger.notice("skipped an empty stream frame")
            }
            return nil
        }
    }

    public func send(_ frame: StreamFrame) async throws {
        try await ready.value.send(.data(frame.encoded()))
    }

    /// Sends a WebSocket ping and returns when the server's pong arrives. The server pings this
    /// client the same way; URLSession answers those itself. Throws `CancellationError` when the
    /// calling task is cancelled, `BelfryStreamClosed` once `close()` has been called, the error
    /// `frames` finished with once the stream has ended, and URLSession's error when the ping
    /// fails. It never waits past any of those, so a frozen server is noticed by the caller's own
    /// timeout rather than URLSession's. Pings may overlap.
    public func ping() async throws {
        let ready = self.ready
        try await pings.ping { pong in
            Task {
                do {
                    try await ready.value.sendPing { pong($0) }
                } catch {
                    pong(error)
                }
            }
        }
    }

    /// Detaches. The terminal keeps running on the server. Open pings throw `BelfryStreamClosed`.
    public func close() {
        pings.end(BelfryStreamClosed())
        let ready = self.ready
        Task { try? await ready.value.cancel(with: .normalClosure, reason: nil) }
    }
}

/// Trusts the server only by its pinned key and answers client-certificate challenges. Only the
/// task-level challenge method is implemented, so URLSession sends connection-level challenges
/// (server trust, client certificate) there with their task, and each task's handshake is
/// recorded until `refusal(after:task:)` or `forget(_:)` takes it.
final class PinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    let serverPin: KeyPin?
    nonisolated(unsafe) let identity: SecIdentity?
    private let handshakes = Mutex<[Int: Handshake]>([:])

    struct Handshake {
        var pinned = false
        var presentedCertificate = false
    }

    init(serverPin: KeyPin?, identity: SecIdentity?) {
        self.serverPin = serverPin
        self.identity = identity
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge, task: task.taskIdentifier)
    }

    /// `BelfryDeviceRefused` when `task` failed with `error` after its server matched the pin and
    /// this device sent its certificate, before any HTTP answer; nil otherwise. Forgets the task.
    func refusal(after error: any Error, task: URLSessionTask) -> BelfryDeviceRefused? {
        let handshake = handshakes.withLock { $0.removeValue(forKey: task.taskIdentifier) }
        guard let handshake, handshake.pinned, task.response == nil, let error = error as? URLError,
              HandshakeRefusal.matches(error, presentedCertificate: handshake.presentedCertificate) else { return nil }
        return BelfryDeviceRefused(code: error.code)
    }

    func forget(_ task: URLSessionTask) {
        _ = handshakes.withLock { $0.removeValue(forKey: task.taskIdentifier) }
    }

    var recordedTaskCount: Int { handshakes.withLock { $0.count } }

    private func handle(_ challenge: URLAuthenticationChallenge, task: Int) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let serverPin, let trust = challenge.protectionSpace.serverTrust,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first, let key = SecCertificateCopyKey(leaf),
                  let pin = try? KeyPin(publicKey: key), pin == serverPin else {
                return (.cancelAuthenticationChallenge, nil)
            }
            handshakes.withLock { $0[task, default: Handshake()].pinned = true }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity else { return (.cancelAuthenticationChallenge, nil) }
            handshakes.withLock { $0[task, default: Handshake()].presentedCertificate = true }
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}
#endif
