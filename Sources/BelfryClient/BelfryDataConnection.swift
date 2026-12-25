// BelfryDataConnection.swift

#if canImport(Security)
import BelfryProtocol
import Foundation
import Synchronization

/// Why a data connection ended, and whether to connect again.
public enum BelfryDataConnectionEnd: Sendable, Equatable {
    /// This client closed it.
    case closed
    /// The server is restarting or handing off (1013), or this connection was replaced by a newer
    /// one from the same device (`BelfryCloseReason.replacedByNewerConnection`). Connect again and
    /// subscribe again; after a restart the new connection's `epoch` will differ.
    case restarting(reason: String)
    /// The server closed it by policy (1008): the device isn't paired or was unpaired, or the
    /// account owner changed. Don't reconnect until that changes.
    case policy(reason: String)
    /// The device's permissions changed while it stayed paired (4001,
    /// `BelfryCloseCode.permissionsChanged`). Connect again now: the new `hello` lists the
    /// capabilities the device has now, and a subscription it lost is refused `notPermitted`.
    case permissionsChanged(reason: String)
    /// A frame either side couldn't use (1002, 1003, 1007, 1009, or a malformed frame from the
    /// server). Reconnecting would fail the same way.
    case protocolError(code: Int, reason: String)
    /// The handshake was refused for the owner's sign-in (a server bound to an account).
    case unauthorized(BelfryAuthChallenge)
    /// The handshake got an HTTP status instead of an upgrade (404 from a server too old to offer
    /// `/v1/connect`).
    case http(status: Int)
    /// Anything else: the server failed (1011), went away (1001), or the network dropped. `code`
    /// is the close code when there was one.
    case failed(code: Int?, reason: String)

    /// Whether a client should connect again (with backoff for `failed` and `http`).
    public var shouldReconnect: Bool {
        switch self {
        case .restarting, .permissionsChanged, .failed: true
        case .http(let status): status >= 500
        case .closed, .policy, .protocolError, .unauthorized: false
        }
    }

    /// The end for a WebSocket closed with `code` and `reason`, read through
    /// `BelfryCloseCode.decode` (URLSession reports 1013 and 4001 as 1005).
    init(closeCode: Int, closeReason: Data?) {
        let (code, text) = BelfryCloseCode.decode(code: closeCode, reason: closeReason)
        switch code {
        case BelfryCloseCode.tryAgainLater: self = .restarting(reason: text)
        case BelfryCloseCode.policy: self = .policy(reason: text)
        case BelfryCloseCode.permissionsChanged: self = .permissionsChanged(reason: text)
        case 1002, 1003, 1007, 1009: self = .protocolError(code: code, reason: text)
        case 0, 1005, 1006: self = .failed(code: nil, reason: text)
        default: self = .failed(code: code, reason: text)
        }
    }
}

/// What a data connection or subscription throws.
public enum BelfryDataError: Error, Sendable, Equatable {
    /// The server refused the open (`unknownService`, `notPermitted`, `badParams`, `limit`...).
    case refused(DataError)
    /// The server ended the subscription (`targetEnded`, `permissionRemoved`, `failed`...). The
    /// same open may be sent again.
    case ended(DataEnded)
    /// The server answered a request with an error.
    case requestFailed(DataError)
    /// The connection ended; see `BelfryDataConnectionEnd.shouldReconnect`.
    case disconnected(BelfryDataConnectionEnd)
    /// This client closed the subscription.
    case closed
    /// A payload or response didn't decode as the type asked for; the subscription was closed.
    case undecodable(String)
}

/// One payload on a subscription: the service's snapshot (or events batch), its `seq` on the
/// channel (from 1, increasing, possibly with gaps) and the `epoch` of the server process that
/// sent it. A consumer that falls behind gets only the newest snapshot, and the events batches it
/// missed merged into one, whose `seq` is the newest batch's: their records in order up to
/// `BelfryDataConnection.maxMergedEventRecords`, with the oldest past that and every batch's own
/// `dropped` added to `dropped`. A pending events batch older than the pending snapshot comes
/// first.
public struct BelfryDataUpdate<Value: Sendable>: Sendable {
    public typealias Kind = BelfryDataKind

    public var kind: Kind
    public var seq: UInt64
    public var epoch: String
    public var value: Value

    public init(kind: Kind, seq: UInt64, epoch: String, value: Value) {
        self.kind = kind
        self.seq = seq
        self.epoch = epoch
        self.value = value
    }
}

extension BelfryDataUpdate: Equatable where Value: Equatable {}

/// Which frame an update came in: a state `snapshot` or an `events` batch.
public enum BelfryDataKind: Sendable, Equatable {
    case snapshot
    case events
}

/// A WebSocket a data connection runs on: URLSession's on macOS, another one on Linux later.
protocol BelfryDataSocket: Sendable {
    func send(_ data: Data) async throws
    /// The next binary message; throws once the socket has closed or failed.
    func receive() async throws -> Data
    /// Closes from this side; does nothing once closed.
    func close(code: Int, reason: String)
    /// Why the socket ended, after `receive()` threw `error`.
    func end(after error: any Error) -> BelfryDataConnectionEnd
    /// The largest message it accepts.
    func setMaximumMessageSize(_ bytes: Int)
    /// Sends a WebSocket ping and calls `pong` when it is answered (nil) or fails; it may call
    /// `pong` more than once.
    func sendPing(_ pong: @escaping @Sendable ((any Error)?) -> Void)
}

/// One `/v1/connect` connection to a server: the server's `hello`, then subscriptions multiplexed
/// on channels. Get one from `BelfryClient.dataConnection()` (shared, opened on demand) or
/// `openDataConnection()`. It closes when `close()` is called or the last reference to it (and
/// its subscriptions) goes away; `ended()` says why it ended and whether to reconnect.
public final class BelfryDataConnection: Sendable {
    /// The server's `hello`: its epoch, the capabilities this device may use and the limits.
    public let hello: DataHello
    let core: DataConnectionCore
    private let owner: AnyObject & Sendable

    init(hello: DataHello, core: DataConnectionCore, owner: AnyObject & Sendable) {
        self.hello = hello
        self.core = core
        self.owner = owner
    }

    deinit {
        core.close()
    }

    /// The server process's random id; a reconnect that sees a new one reached a restarted server.
    public var epoch: String { hello.epoch }
    /// `hello.capabilities` parsed; names this build doesn't know are kept, entries that don't
    /// parse are skipped.
    public var capabilities: [DataCapability] { hello.capabilities.dataCapabilities }
    public var limits: DataLimits { hello.limits }

    /// Nil while open.
    public var end: BelfryDataConnectionEnd? { core.end }

    /// Returns once the connection has ended, with why.
    public func ended() async -> BelfryDataConnectionEnd {
        await core.ended()
    }

    /// Closes the connection and every subscription on it (their updates finish with
    /// `BelfryDataError.disconnected(.closed)`).
    public func close() {
        core.close()
    }

    /// Sends a WebSocket ping and returns when the server's pong arrives, to tell a frozen server
    /// from a quiet one. Throws `CancellationError` when the calling task is cancelled,
    /// `BelfryDataError.disconnected` with why once the connection has ended (`.closed` after
    /// `close()`), and URLSession's error when the ping fails. It never waits past any of those,
    /// so the caller's own timeout decides how long a frozen server gets. Pings may overlap.
    public func ping() async throws {
        try await core.ping()
    }

    /// Opens a subscription whose updates carry the payload's raw JSON. Returns once the server
    /// has opened it; throws `BelfryDataError.refused` when it refuses, `.disconnected` when the
    /// connection ends first.
    public func subscribe(_ open: DataOpen) async throws -> BelfryDataSubscription<Data> {
        try await self.open(open) { $0 }
    }

    /// Opens a subscription whose updates are decoded as `Value` (the service's snapshot type, or
    /// a `DataEventBatch` for an events topic). A payload that doesn't decode ends the updates
    /// with `BelfryDataError.undecodable` and closes the subscription, as does an events payload
    /// that isn't a batch.
    public func subscribe<Value: Decodable & Sendable>(_ open: DataOpen, as type: Value.Type) async throws
        -> BelfryDataSubscription<Value> {
        try await self.open(open) { try BelfryJSON.decoder().decode(type, from: $0) }
    }

    /// Opens `service/version`'s `topic` with typed params, decoding updates as `Value`.
    public func subscribe<Value: Decodable & Sendable, Params: Encodable>(
        service: String, version: Int, topic: String, params: Params, as type: Value.Type
    ) async throws -> BelfryDataSubscription<Value> {
        let open = DataOpen(service: service, version: version, topic: topic, params: try JSONValue(encoding: params))
        return try await subscribe(open, as: type)
    }

    /// The most records an events update holds when batches that arrived while the consumer was
    /// busy are merged; the oldest past it are counted in `dropped`.
    public static let maxMergedEventRecords = 2_000

    private func open<Value: Sendable>(_ open: DataOpen, decode: @escaping @Sendable (Data) throws -> Value) async throws
        -> BelfryDataSubscription<Value> {
        let buffer = DataUpdateBuffer(maxMergedRecords: Self.maxMergedEventRecords)
        let sink = DataConnectionCore.Sink(
            deliver: { kind, seq, epoch, json in buffer.push(kind: kind, seq: seq, epoch: epoch, json: json) },
            discard: { json in buffer.discard(json) },
            finish: { error in buffer.finish(throwing: error) })
        let (channel, opened) = try await core.open(open, sink: sink)
        buffer.onStop { [weak core] in
            guard let core else { return }
            Task { await core.closeChannel(channel) }
        }
        // A task cancelled between calls makes the stream drop this closure without calling it, so
        // the reader stops the buffer (closing the channel) when it is released.
        let reader = DataUpdateBuffer.Reader(buffer)
        let updates = AsyncThrowingStream<BelfryDataUpdate<Value>, any Error> {
            guard let payload = try await reader.buffer.next() else { return nil }
            do {
                return BelfryDataUpdate(kind: payload.kind, seq: payload.seq, epoch: payload.epoch, value: try decode(payload.json()))
            } catch {
                reader.buffer.stop()
                throw BelfryDataError.undecodable(String(describing: error))
            }
        }
        return BelfryDataSubscription(connection: self, channel: channel, opened: opened, updates: updates)
    }
}

/// One subscription on a data connection. Iterate it (or `updates`, once) for its payloads. The
/// updates finish without error after `close()`, and throw `BelfryDataError.ended` when the
/// server ends it or `.disconnected` when the connection ends. Dropping it, or cancelling the
/// task iterating it, closes it.
public final class BelfryDataSubscription<Value: Sendable>: AsyncSequence, Sendable {
    public typealias Element = BelfryDataUpdate<Value>
    public typealias AsyncIterator = AsyncThrowingStream<BelfryDataUpdate<Value>, any Error>.Iterator

    public let connection: BelfryDataConnection
    public let channel: UInt32
    /// The server's `opened`: the service, version, dialect and field groups it fills.
    public let opened: DataOpened
    public let updates: AsyncThrowingStream<BelfryDataUpdate<Value>, any Error>
    private let closed = Mutex(false)

    init(connection: BelfryDataConnection, channel: UInt32, opened: DataOpened,
         updates: AsyncThrowingStream<BelfryDataUpdate<Value>, any Error>) {
        self.connection = connection
        self.channel = channel
        self.opened = opened
        self.updates = updates
    }

    deinit {
        guard !closed.withLock({ $0 }) else { return }
        let core = connection.core, channel = self.channel
        Task { await core.closeChannel(channel) }
    }

    public func makeAsyncIterator() -> AsyncIterator { updates.makeAsyncIterator() }

    /// Asks the server to stop sending until `resume()`. Never refused for rate. Payloads that
    /// were already on their way are dropped here; for events, their records and `dropped` are
    /// added to the `dropped` of the next events update after `resume()`.
    public func pause() async {
        guard !closed.withLock({ $0 }) else { return }
        await connection.core.setPaused(channel, true)
    }

    /// Asks the server to send again; it sends one fresh snapshot first. Never refused for rate.
    public func resume() async {
        guard !closed.withLock({ $0 }) else { return }
        await connection.core.setPaused(channel, false)
    }

    /// Ends the subscription; `updates` finish without error. Never refused for rate.
    public func close() async {
        guard !closed.withLock({ let was = $0; $0 = true; return was }) else { return }
        await connection.core.closeChannel(channel)
    }

    /// Sends a request on this subscription and returns the server's answer. Throws
    /// `BelfryDataError.requestFailed` with the server's code (`unknownRequest`, `badParams`,
    /// `notFound`, `limit`...), `.closed` after `close()`, `.disconnected` when the connection ends.
    public func request(_ request: DataRequest) async throws -> JSONValue {
        guard !closed.withLock({ $0 }) else { throw BelfryDataError.closed }
        switch try await connection.core.request(request, on: channel) {
        case .ok(let value): return value
        case .error(let error): throw BelfryDataError.requestFailed(error)
        }
    }

    /// Sends request `name` with typed `params` and decodes the answer as `Response`.
    public func request<Params: Encodable, Response: Decodable>(_ name: String, params: Params,
                                                               as type: Response.Type) async throws -> Response {
        try Self.decode(try await request(DataRequest(name: name, params: JSONValue(encoding: params))), as: type)
    }

    /// Sends request `name` without params and decodes the answer as `Response`.
    public func request<Response: Decodable>(_ name: String, as type: Response.Type) async throws -> Response {
        try Self.decode(try await request(DataRequest(name: name)), as: type)
    }

    private static func decode<Response: Decodable>(_ value: JSONValue, as type: Response.Type) throws -> Response {
        do {
            return try value.decode(type)
        } catch {
            throw BelfryDataError.undecodable(String(describing: error))
        }
    }
}

/// A data connection's state: the channels, the requests waiting for answers and the reader.
/// Everything that resumes a continuation or finishes a stream runs outside the lock.
final class DataConnectionCore: Sendable {
    struct Sink: Sendable {
        /// False when the payload didn't decode; the sink has already finished its stream.
        let deliver: @Sendable (BelfryDataKind, UInt64, String, Data) -> Bool
        /// An events batch that arrived while the channel was paused.
        var discard: @Sendable (Data) -> Void = { _ in }
        let finish: @Sendable ((any Error)?) -> Void
    }

    private struct Channel {
        let sink: Sink
        var opening: CheckedContinuation<(UInt32, DataOpened), any Error>?
        var paused = false
        var lastSeq: UInt64 = 0
    }

    private struct Request {
        let channel: UInt32
        let continuation: CheckedContinuation<DataResponse, any Error>
    }

    private struct State {
        var hello: DataHello?
        var helloWaiter: CheckedContinuation<DataHello, any Error>?
        var end: BelfryDataConnectionEnd?
        var endWaiters: [CheckedContinuation<BelfryDataConnectionEnd, Never>] = []
        var closing = false
        var nextChannel: UInt32 = 1
        var nextRequest: UInt32 = 1
        var channels: [UInt32: Channel] = [:]
        var requests: [UInt32: Request] = [:]

        /// Takes the requests waiting on `channel`: the server never answers them once it closes
        /// or ends.
        mutating func takeRequests(on channel: UInt32) -> [CheckedContinuation<DataResponse, any Error>] {
            let taken = requests.filter { $0.value.channel == channel }
            for id in taken.keys { requests[id] = nil }
            return taken.values.map(\.continuation)
        }
    }

    private let socket: any BelfryDataSocket
    private let state = Mutex(State())
    let pings = PingWaiters()

    init(socket: any BelfryDataSocket) {
        self.socket = socket
    }

    var end: BelfryDataConnectionEnd? { state.withLock { $0.end } }

    /// Reads until the socket ends; returns the server's `hello` once it arrives, or throws why
    /// the connection ended first (`BelfryClientError.unauthorized` for a refused sign-in).
    func start() async throws -> DataHello {
        Task { await self.read() }
        let hello = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DataHello, any Error>) in
                let outcome: Result<DataHello, any Error>? = state.withLock { state in
                    if let hello = state.hello { return .success(hello) }
                    if let end = state.end { return .failure(Self.connectError(end)) }
                    state.helloWaiter = continuation
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            self.close()
        }
        socket.setMaximumMessageSize(max(hello.limits.maxMessageBytes, DataLimits.standard.maxMessageBytes))
        return hello
    }

    private static func connectError(_ end: BelfryDataConnectionEnd) -> any Error {
        if case .unauthorized(let challenge) = end { return BelfryClientError.unauthorized(challenge) }
        return BelfryDataError.disconnected(end)
    }

    func ended() async -> BelfryDataConnectionEnd {
        await withCheckedContinuation { continuation in
            let end: BelfryDataConnectionEnd? = state.withLock { state in
                if let end = state.end { return end }
                state.endWaiters.append(continuation)
                return nil
            }
            if let end { continuation.resume(returning: end) }
        }
    }

    func close() {
        let first = state.withLock { state in
            defer { state.closing = true }
            return !state.closing && state.end == nil
        }
        guard first else { return }
        // Before the socket closes, so an open ping throws `.closed` rather than the socket's error.
        pings.end(BelfryDataError.disconnected(.closed))
        socket.close(code: 1000, reason: "")
        finish(.closed)
    }

    // MARK: - Reading

    private func read() async {
        while true {
            let data: Data
            do {
                data = try await socket.receive()
            } catch {
                let closing = state.withLock { $0.closing }
                finish(closing ? .closed : socket.end(after: error))
                return
            }
            let frame: DataFrame
            do throws(DataFrame.DecodeError) {
                frame = try DataFrame(decoding: data)
            } catch {
                // A type added after this build; skipping it is the protocol's rule.
                if case .unknownType = error { continue }
                fail(.protocolError(code: 1002, reason: "malformed frame"))
                return
            }
            if !route(frame) { return }
        }
    }

    /// Ends the connection for a fault on this side.
    private func fail(_ end: BelfryDataConnectionEnd) {
        let code = if case .protocolError(let code, _) = end { code } else { 1011 }
        socket.close(code: code, reason: "")
        finish(end)
    }

    /// Hands one frame to whoever waits for it; false once the connection has ended.
    private func route(_ frame: DataFrame) -> Bool {
        var actions: [() -> Void] = []
        var malformed = false
        state.withLock { state in
            if state.hello == nil {
                guard case .hello(let hello) = frame else {
                    malformed = true
                    return
                }
                state.hello = hello
                if let waiter = state.helloWaiter {
                    state.helloWaiter = nil
                    actions.append { waiter.resume(returning: hello) }
                }
                return
            }
            switch frame {
            case .opened(let channel, let opened):
                guard let waiter = state.channels[channel]?.opening else { return }
                state.channels[channel]?.opening = nil
                actions.append { waiter.resume(returning: (channel, opened)) }
            case .refused(let channel, let error):
                guard let waiter = state.channels[channel]?.opening, let removed = state.channels.removeValue(forKey: channel) else { return }
                actions.append {
                    waiter.resume(throwing: BelfryDataError.refused(error))
                    removed.sink.finish(nil)
                }
            case .ended(let channel, let ended):
                guard let removed = state.channels.removeValue(forKey: channel) else { return }
                let requests = state.takeRequests(on: channel)
                actions.append {
                    removed.opening?.resume(throwing: BelfryDataError.ended(ended))
                    removed.sink.finish(BelfryDataError.ended(ended))
                    for request in requests { request.resume(throwing: BelfryDataError.ended(ended)) }
                }
            case .response(_, let id, let response):
                guard let waiter = state.requests.removeValue(forKey: id) else { return }
                actions.append { waiter.continuation.resume(returning: response) }
            case .snapshot(let channel, let seq, let json), .events(let channel, let seq, let json):
                // Nothing for a channel that is closed, still opening or paused, and nothing older
                // than what was delivered.
                guard var open = state.channels[channel], open.opening == nil, seq > open.lastSeq,
                      let epoch = state.hello?.epoch else { return }
                if open.paused {
                    // A batch already on its way when pause was sent: its records are counted in the
                    // next events update instead. Resume sends a fresh snapshot, so those just go.
                    guard case .events = frame else { return }
                    open.lastSeq = seq
                    state.channels[channel] = open
                    actions.append { open.sink.discard(json) }
                    return
                }
                open.lastSeq = seq
                state.channels[channel] = open
                let kind: BelfryDataKind = if case .snapshot = frame { .snapshot } else { .events }
                actions.append { [weak self] in
                    if !open.sink.deliver(kind, seq, epoch, json) {
                        Task { await self?.closeChannel(channel) }
                    }
                }
            case .hello, .open, .pause, .resume, .close, .request:
                return
            }
        }
        if malformed {
            fail(.protocolError(code: 1002, reason: "the first frame was not hello"))
            return false
        }
        for action in actions { action() }
        return true
    }

    /// Ends every subscription, request and waiter with `end`.
    private func finish(_ end: BelfryDataConnectionEnd) {
        let taken = state.withLock { state -> (State)? in
            guard state.end == nil else { return nil }
            state.end = end
            let taken = state
            state.helloWaiter = nil
            state.endWaiters.removeAll()
            state.channels.removeAll()
            state.requests.removeAll()
            return taken
        }
        guard let taken else { return }
        let error = BelfryDataError.disconnected(end)
        pings.end(error)
        taken.helloWaiter?.resume(throwing: Self.connectError(end))
        for channel in taken.channels.values {
            channel.opening?.resume(throwing: error)
            channel.sink.finish(error)
        }
        for request in taken.requests.values { request.continuation.resume(throwing: error) }
        for waiter in taken.endWaiters { waiter.resume(returning: end) }
    }

    // MARK: - Sending

    func ping() async throws {
        let socket = self.socket
        try await pings.ping { socket.sendPing($0) }
    }

    private func send(_ frame: DataFrame) async {
        do {
            try await socket.send(frame.encoded())
        } catch {
            let closing = state.withLock { $0.closing || $0.end != nil }
            if !closing { fail(.failed(code: nil, reason: "send failed")) }
        }
    }

    func open(_ open: DataOpen, sink: Sink) async throws -> (UInt32, DataOpened) {
        try await withCheckedThrowingContinuation { continuation in
            let channel: UInt32? = state.withLock { state in
                guard state.end == nil else { return nil }
                let channel = state.nextChannel
                state.nextChannel = channel == .max ? 1 : channel + 1
                state.channels[channel] = Channel(sink: sink, opening: continuation)
                return channel
            }
            guard let channel else {
                continuation.resume(throwing: BelfryDataError.disconnected(end ?? .closed))
                return
            }
            Task { await self.send(.open(channel: channel, open)) }
        }
    }

    func setPaused(_ channel: UInt32, _ paused: Bool) async {
        let changed = state.withLock { state in
            guard state.end == nil, var open = state.channels[channel], open.paused != paused else { return false }
            open.paused = paused
            state.channels[channel] = open
            return true
        }
        guard changed else { return }
        await send(paused ? .pause(channel: channel) : .resume(channel: channel))
    }

    func closeChannel(_ channel: UInt32) async {
        let (removed, requests) = state.withLock { state -> (Channel?, [CheckedContinuation<DataResponse, any Error>]) in
            guard state.end == nil, let removed = state.channels.removeValue(forKey: channel) else { return (nil, []) }
            return (removed, state.takeRequests(on: channel))
        }
        guard let removed else { return }
        removed.opening?.resume(throwing: BelfryDataError.closed)
        removed.sink.finish(nil)
        for request in requests { request.resume(throwing: BelfryDataError.closed) }
        await send(.close(channel: channel))
    }

    func request(_ request: DataRequest, on channel: UInt32) async throws -> DataResponse {
        let id: UInt32 = state.withLock { state in
            let id = state.nextRequest
            state.nextRequest = id &+ 1
            return id
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DataResponse, any Error>) in
                let end: BelfryDataConnectionEnd? = state.withLock { state in
                    if let end = state.end { return end }
                    if Task.isCancelled { return nil }
                    state.requests[id] = Request(channel: channel, continuation: continuation)
                    return nil
                }
                if let end {
                    continuation.resume(throwing: BelfryDataError.disconnected(end))
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    Task { await self.send(.request(channel: channel, requestID: id, request)) }
                }
            }
        } onCancel: {
            let waiter = state.withLock { $0.requests.removeValue(forKey: id) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// A data connection's WebSocket through URLSession, with the client's pinning delegate.
final class URLSessionDataSocket: BelfryDataSocket {
    private let task: URLSessionWebSocketTask
    private let failed = Mutex<(any Error)?>(nil)

    /// The error the first failed `receive()` threw.
    var failure: (any Error)? { failed.withLock { $0 } }

    init(task: URLSessionWebSocketTask) {
        self.task = task
        task.maximumMessageSize = DataLimits.standard.maxMessageBytes
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> Data {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                failed.withLock { if $0 == nil { $0 = error } }
                throw error
            }
            switch message {
            case .data(let data): return data
            case .string: continue
            @unknown default: continue
            }
        }
    }

    func close(code: Int, reason: String) {
        task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: Data(reason.utf8))
    }

    func end(after error: any Error) -> BelfryDataConnectionEnd {
        if let challenge = BelfryClient.challenge(task.response) { return .unauthorized(challenge) }
        if let http = task.response as? HTTPURLResponse, http.statusCode != 101 { return .http(status: http.statusCode) }
        let code = task.closeCode.rawValue
        if code == URLSessionWebSocketTask.CloseCode.invalid.rawValue, task.closeReason == nil {
            return .failed(code: nil, reason: (error as NSError).localizedDescription)
        }
        return BelfryDataConnectionEnd(closeCode: code, closeReason: task.closeReason)
    }

    func setMaximumMessageSize(_ bytes: Int) {
        task.maximumMessageSize = bytes
    }

    func sendPing(_ pong: @escaping @Sendable ((any Error)?) -> Void) {
        task.sendPing { pong($0) }
    }
}
#endif
