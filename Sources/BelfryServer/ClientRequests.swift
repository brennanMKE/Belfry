// ClientRequests.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// Limits on client requests (issue 0168), per terminal.
public struct ClientRequestLimits: Sendable, Equatable {
    /// How long the controller has to answer before the requester gets `noAnswer`.
    public var answerTimeout: Duration
    /// Requests per terminal in any 60 s, answered or not.
    public var perMinute: Int

    public init(answerTimeout: Duration = .seconds(10), perMinute: Int = 5) {
        precondition(perMinute > 0)
        self.answerTimeout = answerTimeout
        self.perMinute = perMinute
    }
}

/// Why a client request was refused before it reached a client: 429 `rate_limited`.
public enum ClientRequestRefusal: Error, Sendable, Equatable {
    /// Another request for this terminal is still waiting for its answer.
    case pending(retryAfterSeconds: Int)
    /// `ClientRequestLimits.perMinute` requests in the last minute.
    case rateLimited(retryAfterSeconds: Int)

    public var retryAfterSeconds: Int {
        switch self {
        case .pending(let seconds), .rateLimited(let seconds): seconds
        }
    }

    public var message: String {
        switch self {
        case .pending: "a request for this terminal is already waiting for the client"
        case .rateLimited: "too many requests for this terminal; retry in \(retryAfterSeconds) s"
        }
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
    private let state = Mutex(State())

    /// `wait` sleeps for the answer timeout (tests pass one they end themselves); `now` dates
    /// requests for the rate.
    public init(limits: ClientRequestLimits = ClientRequestLimits(), now: @escaping @Sendable () -> Date = { Date() },
                wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.limits = limits
        self.now = now
        self.wait = wait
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

    struct State {
        var nextStream: UInt64 = 1
        var streams: [UInt64: Stream] = [:]
        var pending: [String: Pending] = [:]
        var recent: [String: [Date]] = [:]
    }

    public struct Registration: Sendable, Hashable {
        let id: UInt64
    }

    /// Registers a terminal stream. `role` is read when a request comes, so a demoted controller
    /// is passed over; `deliver` sends a frame on the stream.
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

    /// Drops a stream; a request it hasn't answered gets `noAnswer` now.
    public func unregister(_ registration: Registration) {
        let continuation: CheckedContinuation<ClientRequestAnswer, Never>? = state.withLock { state in
            guard let stream = state.streams.removeValue(forKey: registration.id) else { return nil }
            guard state.pending[stream.terminal]?.stream == registration.id else { return nil }
            return state.pending.removeValue(forKey: stream.terminal)?.continuation
        }
        continuation?.resume(returning: .noAnswer)
    }

    /// A stream's reply. Ignored unless it is the answer to the request sent on that stream.
    public func reply(_ reply: ClientRequestReply, from registration: Registration) {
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
        Self.logger.notice("\(LogText.clientRequest(response.id, terminal, token: token, target: target, answer: response.answer.answer.rawValue), privacy: .public)")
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
}
