// LocalTierClient.swift

import BelfryProtocol
import Foundation

/// What the `belfry` CLI needs from a Belfry server's local tier: the `BelfryLocalPaths` routes,
/// the public terminal routes and `/v1/stream`, as the caller's local client. Secrets are passed
/// per call and must travel only in `BelfryHeaders.secret`.
public protocol LocalTierClient: Sendable {
    func terminals(labels: [String: String]) async throws -> [TerminalInfo]
    func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal
    func terminate(_ id: String) async throws
    func forget(_ id: String) async throws
    func signal(_ id: String, _ signal: Int32, secret: String?) async throws
    func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws
    func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws
    func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String]
    /// `GET /v1/terminals/{id}/output`: recent output without attaching.
    func output(_ id: String, _ request: TerminalOutputRequest) async throws -> TerminalOutputResult
    /// Frames in the order of `/v1/stream`: replay, `replayEnd`, geometry, status if set, live.
    func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream
    /// `GET /v1/local/status`: what the host serves (issue 0029).
    func serverStatus() async throws -> BelfryStatusReport
}

extension LocalTierClient {
    public func serverStatus() async throws -> BelfryStatusReport {
        throw LocalTierError.failed("this client can't read the server's status")
    }
}

public protocol LocalTierStream: Sendable {
    var frames: AsyncThrowingStream<StreamFrame, any Error> { get }
    func send(_ frame: StreamFrame) async throws
    func close() async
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

    public var message: String {
        switch self {
        case .notFound(let id): "no terminal \(id)"
        case .refused(let why), .invalid(let why), .unavailable(let why), .failed(let why): why
        }
    }
}
