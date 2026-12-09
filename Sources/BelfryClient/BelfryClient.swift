// BelfryClient.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import Security

public enum BelfryClientError: Error, Sendable, Equatable {
    case http(status: Int, message: String)
    case invalidResponse
    case protocolMismatch(server: ClosedRange<Int>)
}

/// Talks to one Belfry server. Over HTTPS the server's key must match `serverPin`, and the
/// client presents `identity` as its certificate; nothing else about the certificate is
/// trusted.
public final class BelfryClient: Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL, serverPin: KeyPin?, identity: SecIdentity?) {
        self.baseURL = baseURL
        let delegate = PinningDelegate(serverPin: serverPin, identity: identity)
        self.session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func info() async throws -> ServerInfo {
        let info: ServerInfo = try await get(BelfryPaths.info)
        guard BelfryProtocolVersion.negotiate(remote: info.protocolRange) != nil else {
            throw BelfryClientError.protocolMismatch(server: info.protocolRange)
        }
        return info
    }

    /// The terminals this device may see: its own, and others' as its permissions allow.
    public func terminals() async throws -> [TerminalInfo] {
        try await get(BelfryPaths.terminals)
    }

    /// This device as the server knows it, with the permissions the server's user gave it.
    public func device() async throws -> DeviceInfo {
        try await get(BelfryPaths.device)
    }

    public func create(_ request: CreateTerminalRequest) async throws -> TerminalInfo {
        var urlRequest = URLRequest(url: url(BelfryPaths.terminals))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try BelfryJSON.encoder().encode(request)
        return try await send(urlRequest)
    }

    public func terminate(_ id: String) async throws {
        var urlRequest = URLRequest(url: url(BelfryPaths.terminal(id)))
        urlRequest.httpMethod = "DELETE"
        let (data, response) = try await session.data(for: urlRequest)
        try Self.check(data, response)
    }

    /// Drops an exited terminal's record; fails with 409 while it is still running.
    public func forget(_ id: String) async throws {
        var urlRequest = URLRequest(url: url(BelfryPaths.forget(id)))
        urlRequest.httpMethod = "POST"
        let (data, response) = try await session.data(for: urlRequest)
        try Self.check(data, response)
    }

    /// Opens a terminal stream. Closing the stream detaches; the terminal keeps running.
    public func stream(_ id: String, role: TerminalRole) -> BelfryStream {
        var components = URLComponents(url: url(BelfryPaths.stream), resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "terminal", value: id), URLQueryItem(name: "role", value: role.rawValue)]
        return BelfryStream(task: session.webSocketTask(with: components.url!))
    }

    // MARK: - Helpers

    private func url(_ path: String) -> URL {
        baseURL.appending(path: path)
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try await send(URLRequest(url: url(path)))
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: request)
        try Self.check(data, response)
        return try BelfryJSON.decoder().decode(T.self, from: data)
    }

    private static func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw BelfryClientError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? BelfryJSON.decoder().decode(ErrorBody.self, from: data))?.error ?? ""
            throw BelfryClientError.http(status: http.statusCode, message: message)
        }
    }
}

/// A live terminal stream over a WebSocket.
public final class BelfryStream: Sendable {
    private let task: URLSessionWebSocketTask
    public let frames: AsyncThrowingStream<StreamFrame, any Error>

    init(task: URLSessionWebSocketTask) {
        self.task = task
        self.frames = AsyncThrowingStream { continuation in
            let receiver = Task {
                do {
                    while !Task.isCancelled {
                        switch try await task.receive() {
                        case .data(let data): continuation.yield(try StreamFrame(decoding: data))
                        case .string: continue
                        @unknown default: continue
                        }
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in receiver.cancel() }
        }
        task.resume()
    }

    public func send(_ frame: StreamFrame) async throws {
        try await task.send(.data(frame.encoded()))
    }

    /// Detaches. The terminal keeps running on the server.
    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

/// Trusts the server only by its pinned key and answers client-certificate challenges.
final class PinningDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    let serverPin: KeyPin?
    nonisolated(unsafe) let identity: SecIdentity?

    init(serverPin: KeyPin?, identity: SecIdentity?) {
        self.serverPin = serverPin
        self.identity = identity
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge)
    }

    private func handle(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let serverPin, let trust = challenge.protectionSpace.serverTrust,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first, let key = SecCertificateCopyKey(leaf),
                  let pin = try? KeyPin(publicKey: key), pin == serverPin else {
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity else { return (.cancelAuthenticationChallenge, nil) }
            return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}
