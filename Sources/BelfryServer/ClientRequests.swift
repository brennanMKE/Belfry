// ClientRequests.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// Limits on client requests (issues 0168, 0187), per terminal.
public struct ClientRequestLimits: Sendable, Equatable {
    /// How long the controller has to answer `open/1`, or to say `received` to a client kind,
    /// before the requester gets `noAnswer`.
    public var answerTimeout: Duration
    /// `open/1` requests per terminal in any 60 s, answered or not.
    public var perMinute: Int
    /// Client-kind requests per terminal in any 60 s, answered or not (issue 0187).
    public var kindPerMinute: Int
    /// Client-kind requests per terminal that may be received and not yet answered, besides the
    /// one waiting for `received`.
    public var maxAcknowledged: Int

    public init(answerTimeout: Duration = .seconds(10), perMinute: Int = 5, kindPerMinute: Int = 20, maxAcknowledged: Int = 4) {
        precondition(perMinute > 0 && kindPerMinute > 0 && maxAcknowledged > 0)
        self.answerTimeout = answerTimeout
        self.perMinute = perMinute
        self.kindPerMinute = kindPerMinute
        self.maxAcknowledged = maxAcknowledged
    }
}

/// Why a client request was refused before it reached a client: 429 `rate_limited`, with
/// `ErrorBody.reason` and `Retry-After`.
public enum ClientRequestRefusal: Error, Sendable, Equatable {
    /// Another request for this terminal is still waiting for its answer (`open/1`), or for
    /// `received`, or the most received ones are waiting for `done` (a client kind).
    case pending(retryAfterSeconds: Int)
    /// Too many requests in the last minute.
    case rateLimited(retryAfterSeconds: Int)

    public var retryAfterSeconds: Int {
        switch self {
        case .pending(let seconds), .rateLimited(let seconds): seconds
        }
    }

    /// `pending` or `rate`, for `ErrorBody.reason`.
    public var reason: String {
        switch self {
        case .pending: "pending"
        case .rateLimited: "rate"
        }
    }

    public var message: String {
        switch self {
        case .pending: "a request for this terminal is already waiting for the client"
        case .rateLimited: "too many requests for this terminal; retry in \(retryAfterSeconds) s"
        }
    }
}

/// A client request's caller isn't part of the terminal (issue 0187): 409 `not_in_terminal`.
public struct ClientRequestCallerRefusal: Error, Sendable, Equatable {
    public var terminal: String

    public init(terminal: String) {
        self.terminal = terminal
    }

    public var message: String {
        "this process isn't part of terminal \(terminal) (not in its shell's session, nor started from its shell, or its parent has exited); run the command from inside the terminal"
    }
}

/// How a client-kind request started (issue 0187): answered at once (`noClient`, `unsupported`),
/// or sent to the controller, with the call to wait on.
public enum ClientKindStart: Sendable {
    case answered(ClientKindResponse)
    case sent(ClientKindCall)
}

/// One client-kind request sent to a controller (issue 0187). `outcome()` waits for how it
/// ended; `callerGone()` withdraws it when the caller goes away.
public final class ClientKindCall: Sendable {
    public let id: String
    public let kind: String
    private let hub: ClientRequests
    private let result = Mutex<(response: ClientKindResponse?, waiters: [CheckedContinuation<ClientKindResponse, Never>])>((nil, []))

    init(id: String, kind: String, hub: ClientRequests) {
        self.id = id
        self.kind = kind
        self.hub = hub
    }

    public func outcome() async -> ClientKindResponse {
        await withCheckedContinuation { continuation in
            let ready: ClientKindResponse? = result.withLock { result in
                if let response = result.response { return response }
                result.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// Tells the controller `cancelled: true, reason: callerGone` and ends the call. Nothing once
    /// it has ended.
    public func callerGone() {
        hub.cancel(id, reason: .callerGone)
    }

    func finish(_ response: ClientKindResponse) {
        let waiters: [CheckedContinuation<ClientKindResponse, Never>] = result.withLock { result in
            guard result.response == nil else { return [] }
            result.response = response
            defer { result.waiters = [] }
            return result.waiters
        }
        for waiter in waiters { waiter.resume(returning: response) }
    }
}

/// Routes client requests (issue 0168) from a terminal's process to the client in control of
/// that terminal. Every terminal stream registers here with what it advertised
/// (`ClientAdvertisement`); a request goes to the one stream that is the controller now, as a
/// `.clientRequest` frame, and only when it listed the request's token. Observers never get one,
/// and nothing goes into the PTY output or the replay. One instance is shared by every server of
/// a host (the device API, the local tier, the browser UI), since the requester is on the local
/// tier and the controller may be on any of them.
public final class ClientRequests: Sendable {
    public let limits: ClientRequestLimits
    private let now: @Sendable () -> Date
    private let wait: @Sendable (Duration) async -> Void
    private let log: @Sendable (String) -> Void
    private let state = Mutex(State())

    /// `wait` sleeps for the answer timeout (tests pass one they end themselves); `now` dates
    /// requests for the rate.
    public convenience init(limits: ClientRequestLimits = ClientRequestLimits(), now: @escaping @Sendable () -> Date = { Date() },
                            wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.init(limits: limits, now: now, wait: wait, log: { Self.logger.notice("\($0, privacy: .public)") })
    }

    /// `log` receives every line this logs (tests read them).
    init(limits: ClientRequestLimits = ClientRequestLimits(), now: @escaping @Sendable () -> Date = { Date() },
         wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         log: @escaping @Sendable (String) -> Void) {
        self.limits = limits
        self.now = now
        self.wait = wait
        self.log = log
    }

    struct Stream {
        var terminal: String
        var advertisement: ClientAdvertisement
        /// The device or local client name, for `unsupported` when the stream sent no `app`.
        var clientName: String
        var role: @Sendable () async -> TerminalRole
        var deliver: @Sendable (StreamFrame) -> Void
    }

    struct Pending {
        var requestID: String?
        var stream: UInt64?
        var continuation: CheckedContinuation<ClientRequestAnswer, Never>?
        var deadline: Date
    }

    /// A client-kind request in flight (issue 0187), by its id.
    struct KindCall {
        var call: ClientKindCall
        var terminal: String
        /// Nil until the controller is found.
        var stream: UInt64?
        var received = false
        var receivedDeadline: Date
        var waitDeadline: Date?
        var wait: Duration
        var bodyBytes: Int
        var timer: Task<Void, Never>?
    }

    struct State {
        var nextStream: UInt64 = 1
        var streams: [UInt64: Stream] = [:]
        var pending: [String: Pending] = [:]
        var recent: [String: [Date]] = [:]
        var calls: [String: KindCall] = [:]
        var kindRecent: [String: [Date]] = [:]
    }

    public struct Registration: Sendable, Hashable {
        let id: UInt64
    }

    /// Registers a terminal stream. `role` is read when a request comes, so a demoted controller
    /// is passed over; `deliver` queues a frame on the stream. It is called under the hub's lock,
    /// to keep `proceed` and `cancelled` in order, so it must only queue and never call back in.
    public func register(terminal: String, advertisement: ClientAdvertisement, clientName: String,
                         role: @escaping @Sendable () async -> TerminalRole,
                         deliver: @escaping @Sendable (StreamFrame) -> Void) -> Registration {
        state.withLock { state in
            let id = state.nextStream
            state.nextStream += 1
            state.streams[id] = Stream(terminal: terminal, advertisement: advertisement, clientName: clientName,
                                       role: role, deliver: deliver)
            return Registration(id: id)
        }
    }

    /// Drops a stream; an `open/1` request it hasn't answered gets `noAnswer` now, a client-kind
    /// request `noAnswer` before `received` and `pending` (`detached`) after.
    public func unregister(_ registration: Registration) {
        let (continuation, ended): (CheckedContinuation<ClientRequestAnswer, Never>?, [KindCall]) = state.withLock { state in
            let ended = state.calls.values.filter { $0.stream == registration.id }
            for call in ended { state.calls.removeValue(forKey: call.call.id) }
            guard let stream = state.streams.removeValue(forKey: registration.id) else { return (nil, ended) }
            guard state.pending[stream.terminal]?.stream == registration.id else { return (nil, ended) }
            return (state.pending.removeValue(forKey: stream.terminal)?.continuation, ended)
        }
        continuation?.resume(returning: .noAnswer)
        for call in ended {
            finish(call, call.received ? ClientKindResponse(answer: .pending, kind: call.call.kind, received: true, reason: .detached)
                                       : ClientKindResponse(answer: .noAnswer, kind: call.call.kind))
        }
    }

    /// A stream's reply. Ignored unless it is the answer to the request sent on that stream.
    public func reply(_ reply: ClientRequestReply, from registration: Registration) {
        if kindReply(reply, from: registration) { return }
        let continuation: CheckedContinuation<ClientRequestAnswer, Never>? = state.withLock { state in
            guard let terminal = state.streams[registration.id]?.terminal, let pending = state.pending[terminal],
                  pending.stream == registration.id, pending.requestID == reply.id else { return nil }
            return state.pending.removeValue(forKey: terminal)?.continuation
        }
        let answer: ClientRequestAnswer = switch reply.answer {
        case .opened, .unsupported: reply.answer
        default: .declined
        }
        continuation?.resume(returning: answer)
    }

    /// Asks the controller of `terminal` to open `url`, which the caller has authorized and
    /// checked (`OpenLink`). Throws `ClientRequestRefusal` past the limits.
    public func open(_ url: String, in terminal: String) async throws(ClientRequestRefusal) -> OpenLinkResponse {
        try await request(ClientRequestToken.open, in: terminal, target: OpenLink.logSummary(url)) {
            ClientRequest(id: $0, token: ClientRequestToken.open, url: url)
        }
    }

    private static var logger: Logger { BelfryLogging.logger("ClientRequests") }

    /// `target` is what the log says the request is for; never a path, query or secret.
    func request(_ token: String, in terminal: String, target: String,
                 _ make: (String) -> ClientRequest) async throws(ClientRequestRefusal) -> OpenLinkResponse {
        let response = try await deliver(token, in: terminal, make)
        log(LogText.clientRequest(response.id, terminal, token: token, target: target, answer: response.answer.answer.rawValue))
        return response.answer
    }

    private func deliver(_ token: String, in terminal: String,
                         _ make: (String) -> ClientRequest) async throws(ClientRequestRefusal) -> (id: String, answer: OpenLinkResponse) {
        let time = now()
        let requestID = UUID().uuidString.lowercased()
        let timeout = Double(limits.answerTimeout.components.seconds)
            + Double(limits.answerTimeout.components.attoseconds) / 1e18
        let candidates: [(UInt64, Stream)] = try state.withLock { state throws(ClientRequestRefusal) in
            if let pending = state.pending[terminal] {
                throw .pending(retryAfterSeconds: max(1, Int(pending.deadline.timeIntervalSince(time).rounded(.up))))
            }
            state.recent = state.recent.filter { $0.value.last.map { time.timeIntervalSince($0) < 60 } ?? false }
            let recent = (state.recent[terminal] ?? []).filter { time.timeIntervalSince($0) < 60 }
            if recent.count >= limits.perMinute, let oldest = recent.first {
                state.recent[terminal] = recent
                throw .rateLimited(retryAfterSeconds: max(1, Int((60 - time.timeIntervalSince(oldest)).rounded(.up))))
            }
            state.recent[terminal] = recent + [time]
            state.pending[terminal] = Pending(requestID: requestID, deadline: time.addingTimeInterval(timeout))
            return state.streams.filter { $0.value.terminal == terminal }.sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
        }
        var controller: (UInt64, Stream)?
        for candidate in candidates where await candidate.1.role() == .controller {
            controller = candidate
            break
        }
        guard let (streamID, stream) = controller, stream.advertisement.accepts(token) else {
            state.withLock { _ = $0.pending.removeValue(forKey: terminal) }
            guard let stream = controller?.1 else { return (requestID, OpenLinkResponse(answer: .noClient, token: token)) }
            return (requestID, OpenLinkResponse(answer: .unsupported, token: token, client: stream.advertisement.app ?? stream.clientName))
        }
        let request = make(requestID)
        let timer = Task { [wait, limits] in
            await wait(limits.answerTimeout)
            guard !Task.isCancelled else { return }
            self.expire(requestID, in: terminal)
        }
        defer { timer.cancel() }
        let answer = await withCheckedContinuation { (continuation: CheckedContinuation<ClientRequestAnswer, Never>) in
            let live = state.withLock { state in
                guard state.streams[streamID] != nil, state.pending[terminal]?.requestID == requestID else { return false }
                state.pending[terminal]?.stream = streamID
                state.pending[terminal]?.continuation = continuation
                return true
            }
            guard live else {
                state.withLock { state in
                    if state.pending[terminal]?.requestID == requestID { state.pending.removeValue(forKey: terminal) }
                }
                continuation.resume(returning: .noAnswer)
                return
            }
            stream.deliver(.clientRequest(request))
        }
        return (requestID, OpenLinkResponse(answer: answer, token: token,
                                            client: answer == .unsupported ? stream.advertisement.app ?? stream.clientName : nil))
    }

    private func expire(_ requestID: String, in terminal: String) {
        let continuation: CheckedContinuation<ClientRequestAnswer, Never>? = state.withLock { state in
            guard state.pending[terminal]?.requestID == requestID else { return nil }
            return state.pending.removeValue(forKey: terminal)?.continuation
        }
        continuation?.resume(returning: .noAnswer)
    }

    /// Whether a request for `terminal` is waiting for its answer (tests).
    func isPending(_ terminal: String) -> Bool {
        state.withLock { $0.pending[terminal]?.continuation != nil }
    }

    // MARK: - Client kinds (issue 0187)

    /// What the controller of `terminal` accepts, or `controlled: false`.
    public func controller(of terminal: String) async -> ClientControllerInfo {
        let candidates = state.withLock { state in
            state.streams.filter { $0.value.terminal == terminal }.sorted { $0.key > $1.key }.map(\.value)
        }
        for candidate in candidates where await candidate.role() == .controller {
            return ClientControllerInfo(controlled: true, accepts: candidate.advertisement.accepts, app: candidate.advertisement.app)
        }
        return ClientControllerInfo(controlled: false)
    }

    /// Sends a request of a client kind to the controller of `terminal`, which the caller has
    /// authorized and checked (`ClientKindRequest.problem`), and waits for its outcome. Task
    /// cancellation withdraws it (`callerGone`).
    public func request(_ kind: String, body: String, wait: Duration, requester: ClientRequester,
                        in terminal: String) async throws(ClientRequestRefusal) -> ClientKindResponse {
        switch try await begin(kind, body: body, wait: wait, requester: requester, in: terminal) {
        case .answered(let response): return response
        case .sent(let call):
            return await withTaskCancellationHandler { await call.outcome() } onCancel: { call.callerGone() }
        }
    }

    /// Checks the limits, finds the controller and, when it accepts `kind`, sends it the request.
    /// Never logs the body.
    public func begin(_ kind: String, body: String, wait: Duration, requester: ClientRequester,
                      in terminal: String) async throws(ClientRequestRefusal) -> ClientKindStart {
        let time = now()
        let requestID = UUID().uuidString.lowercased()
        let call = ClientKindCall(id: requestID, kind: kind, hub: self)
        let bodyBytes = body.utf8.count
        let candidates: [(UInt64, Stream)] = try state.withLock { state throws(ClientRequestRefusal) in
            let mine = state.calls.values.filter { $0.terminal == terminal }
            if let waiting = mine.first(where: { !$0.received }) {
                throw .pending(retryAfterSeconds: Self.seconds(from: time, to: waiting.receivedDeadline))
            }
            let acknowledged = mine.filter(\.received)
            if acknowledged.count >= limits.maxAcknowledged {
                let soonest = acknowledged.compactMap(\.waitDeadline).min() ?? time
                throw .pending(retryAfterSeconds: Self.seconds(from: time, to: soonest))
            }
            state.kindRecent = state.kindRecent.filter { $0.value.last.map { time.timeIntervalSince($0) < 60 } ?? false }
            let recent = (state.kindRecent[terminal] ?? []).filter { time.timeIntervalSince($0) < 60 }
            if recent.count >= limits.kindPerMinute, let oldest = recent.first {
                state.kindRecent[terminal] = recent
                throw .rateLimited(retryAfterSeconds: Self.seconds(from: time, to: oldest.addingTimeInterval(60)))
            }
            state.kindRecent[terminal] = recent + [time]
            state.calls[requestID] = KindCall(call: call, terminal: terminal,
                                              receivedDeadline: time.addingTimeInterval(Self.interval(limits.answerTimeout)),
                                              wait: wait, bodyBytes: bodyBytes)
            return state.streams.filter { $0.value.terminal == terminal }.sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
        }
        var controller: (UInt64, Stream)?
        for candidate in candidates where await candidate.1.role() == .controller {
            controller = candidate
            break
        }
        guard let (streamID, stream) = controller, stream.advertisement.accepts(kind) else {
            state.withLock { _ = $0.calls.removeValue(forKey: requestID) }
            let response = controller.map {
                ClientKindResponse(answer: .unsupported, kind: kind, app: $0.1.advertisement.app ?? $0.1.clientName)
            } ?? ClientKindResponse(answer: .noClient, kind: kind)
            logKind(requestID, terminal, bodyBytes: bodyBytes, response)
            return .answered(response)
        }
        let timer = Task { [wait = self.wait, limits] in
            await wait(limits.answerTimeout)
            guard !Task.isCancelled else { return }
            self.expire(requestID, received: false)
        }
        let live = state.withLock { state in
            guard state.streams[streamID] != nil, state.calls[requestID] != nil else { return false }
            state.calls[requestID]?.stream = streamID
            state.calls[requestID]?.timer = timer
            return true
        }
        guard live else {
            timer.cancel()
            state.withLock { _ = $0.calls.removeValue(forKey: requestID) }
            let response = ClientKindResponse(answer: .noAnswer, kind: kind)
            logKind(requestID, terminal, bodyBytes: bodyBytes, response)
            return .answered(response)
        }
        stream.deliver(.clientRequest(ClientRequest(id: requestID, token: kind, body: body, requester: requester,
                                                    wait: Int(Self.interval(wait).rounded(.up)))))
        return .sent(call)
    }

    /// Ends a call early; the controller is told `cancelled` with `reason`.
    func cancel(_ requestID: String, reason: ClientRequestCancelReason) {
        guard let call = take(requestID, cancelling: reason, if: { _ in true }) else { return }
        finish(call, ClientKindResponse(answer: call.received ? .pending : .noAnswer, kind: call.call.kind, received: call.received),
               note: reason.rawValue)
    }

    /// A timer ran out: before `received`, `noAnswer`; after, `pending` (`timedOut`). Either way
    /// the controller is told `cancelled` (`timedOut`).
    private func expire(_ requestID: String, received: Bool) {
        guard let call = take(requestID, cancelling: .timedOut, if: { $0.received == received }) else { return }
        finish(call, received ? ClientKindResponse(answer: .pending, kind: call.call.kind, received: true, reason: .timedOut)
                              : ClientKindResponse(answer: .noAnswer, kind: call.call.kind))
    }

    /// Removes the call when `condition` holds and tells its stream `cancelled` with `reason`. The
    /// frame is queued under the lock, as `proceed` is, so a client never sees `proceed` after
    /// `cancelled`.
    private func take(_ requestID: String, cancelling reason: ClientRequestCancelReason,
                      if condition: (KindCall) -> Bool) -> KindCall? {
        state.withLock { state in
            guard let call = state.calls[requestID], condition(call) else { return nil }
            state.calls.removeValue(forKey: requestID)
            if let stream = call.stream, let deliver = state.streams[stream]?.deliver {
                deliver(.clientRequest(ClientRequest(id: requestID, token: call.call.kind, cancelled: true, reason: reason)))
            }
            return call
        }
    }

    /// The stream is no longer the controller (another client took control): its calls end now,
    /// `noAnswer` before `received` and `pending` (`detached`) after, and it is told `cancelled`
    /// (`controlMoved`).
    public func demoted(_ registration: Registration) {
        let ended: [KindCall] = state.withLock { state in
            let ended = state.calls.values.filter { $0.stream == registration.id }
            let deliver = state.streams[registration.id]?.deliver
            for call in ended {
                state.calls.removeValue(forKey: call.call.id)
                deliver?(.clientRequest(ClientRequest(id: call.call.id, token: call.call.kind, cancelled: true, reason: .controlMoved)))
            }
            return ended
        }
        for call in ended {
            finish(call, call.received ? ClientKindResponse(answer: .pending, kind: call.call.kind, received: true, reason: .detached)
                                       : ClientKindResponse(answer: .noAnswer, kind: call.call.kind), note: "controlMoved")
        }
    }

    private func finish(_ call: KindCall, _ response: ClientKindResponse, note: String? = nil) {
        call.timer?.cancel()
        logKind(call.call.id, call.terminal, bodyBytes: call.bodyBytes, response, note: note)
        call.call.finish(response)
    }

    /// A reply to a client-kind request; false when `reply` isn't one (it may be `open/1`'s).
    private func kindReply(_ reply: ClientRequestReply, from registration: Registration) -> Bool {
        enum Step {
            case ignore
            case proceeded
            case end(KindCall, ClientKindResponse)
        }
        let time = now()
        let step: Step? = state.withLock { state in
            guard var call = state.calls[reply.id] else { return nil }
            guard call.stream == registration.id, let deliver = state.streams[registration.id]?.deliver else { return .ignore }
            let kind = call.call.kind
            if !call.received {
                switch reply.answer {
                case .received:
                    call.received = true
                    call.waitDeadline = time.addingTimeInterval(Self.interval(call.wait))
                    call.timer?.cancel()
                    call.timer = Task { [wait = self.wait, duration = call.wait] in
                        await wait(duration)
                        guard !Task.isCancelled else { return }
                        self.expire(reply.id, received: true)
                    }
                    state.calls[reply.id] = call
                    deliver(.clientRequest(ClientRequest(id: reply.id, token: kind, proceed: true)))
                    return .proceeded
                case .unsupported:
                    state.calls.removeValue(forKey: reply.id)
                    let stream = state.streams[registration.id]
                    return .end(call, ClientKindResponse(answer: .unsupported, kind: kind,
                                                         app: stream.map { $0.advertisement.app ?? $0.clientName }))
                case .declined:
                    state.calls.removeValue(forKey: reply.id)
                    return .end(call, ClientKindResponse(answer: .declined, kind: kind))
                default:
                    return .ignore
                }
            }
            switch reply.answer {
            case .done where (reply.body?.utf8.count ?? 0) <= ClientKindRequests.maxBodyBytes:
                state.calls.removeValue(forKey: reply.id)
                return .end(call, ClientKindResponse(answer: .done, kind: kind, received: true, body: reply.body))
            case .declined:
                state.calls.removeValue(forKey: reply.id)
                return .end(call, ClientKindResponse(answer: .declined, kind: kind, received: true))
            default:
                return .ignore
            }
        }
        switch step {
        case nil: return false
        case .ignore?: return true
        case .proceeded?:
            break
        case .end(let call, let response)?:
            finish(call, response)
        }
        return true
    }

    /// Never the body: its size, the kind and the outcome.
    private func logKind(_ requestID: String, _ terminal: String, bodyBytes: Int, _ response: ClientKindResponse, note: String? = nil) {
        let answer = response.answer.rawValue + (response.received ? ", received" : "")
            + (response.reason.map { " (\($0.rawValue))" } ?? "") + (note.map { ", \($0)" } ?? "")
        log(LogText.clientRequest(requestID, terminal, token: response.kind, target: "a \(bodyBytes)-byte body", answer: answer))
    }

    /// Requests of client kinds still in flight for `terminal` (tests).
    func kindCalls(_ terminal: String) -> Int {
        state.withLock { $0.calls.values.filter { $0.terminal == terminal }.count }
    }

    static func interval(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    static func seconds(from time: Date, to deadline: Date) -> Int {
        max(1, Int(deadline.timeIntervalSince(time).rounded(.up)))
    }
}
