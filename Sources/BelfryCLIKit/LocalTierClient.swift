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
    /// Frames in the order of `/v1/stream`: replay, `replayEnd`, geometry, status if set, live.
    func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream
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

/// The transport over the server's Unix socket.
///
/// 0011: not built yet. It needs PhotonHTTP's Unix HTTP and WebSocket client (0.0.2); until
/// then every call reports `unavailable`. Fill it in with requests to `BelfryLocalPaths` and
/// `BelfryPaths`, `BelfryHeaders.client` set to `client` and `BelfryHeaders.secret` when a secret
/// is given, mapping 404/409/400 to `LocalTierError`.
public struct UnixSocketLocalTierClient: LocalTierClient {
    public let socketPath: String
    public let client: String

    public init(socketPath: String, client: String) {
        self.socketPath = socketPath
        self.client = client
    }

    private var notBuilt: LocalTierError {
        .unavailable("can't reach \(socketPath): the local socket transport isn't built yet (issue 0011)")
    }

    public func terminals(labels: [String: String]) async throws -> [TerminalInfo] { throw notBuilt }
    public func create(_ request: LocalCreateRequest) async throws -> CreatedTerminal { throw notBuilt }
    public func terminate(_ id: String) async throws { throw notBuilt }
    public func forget(_ id: String) async throws { throw notBuilt }
    public func signal(_ id: String, _ signal: Int32, secret: String?) async throws { throw notBuilt }
    public func setAttention(_ id: String, _ attention: TerminalAttention, secret: String?) async throws { throw notBuilt }
    public func setStatus(_ id: String, _ status: TerminalStatus?, secret: String?) async throws { throw notBuilt }
    public func updateLabels(_ id: String, _ request: LocalLabelsRequest, secret: String?) async throws -> [String: String] {
        throw notBuilt
    }
    public func attach(_ id: String, role: TerminalRole, secret: String?) async throws -> any LocalTierStream { throw notBuilt }
}
