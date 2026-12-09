// BelfryServer.swift

import BelfryIdentity
import BelfryProtocol
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import Router
import WebSockets

/// The Belfry HTTP server: a REST API for listing, creating and ending terminals, and a
/// WebSocket stream per attached client. Over TLS, every connection must present a client
/// certificate whose key is in `devices`; the handshake fails otherwise, before any HTTP is
/// parsed.
public struct BelfryServer: Sendable {
    public struct Configuration: Sendable {
        public var host: String
        public var port: UInt16
        /// Nil serves cleartext; only for tests and loopback development.
        public var identity: TLSIdentity?
        public var info: ServerInfo

        public init(host: String = "127.0.0.1", port: UInt16 = 0, identity: TLSIdentity? = nil, info: ServerInfo) {
            self.host = host
            self.port = port
            self.identity = identity
            self.info = info
        }
    }

    public let configuration: Configuration
    public let provider: any PTYProvider
    public let devices: any PairedDeviceStore

    public init(configuration: Configuration, provider: any PTYProvider, devices: any PairedDeviceStore) {
        self.configuration = configuration
        self.provider = provider
        self.devices = devices
    }

    /// Runs until `shutdown` resolves, then drains. `onListening` gets the bound addresses.
    public func run(onListening: @escaping @Sendable ([String]) -> Void = { _ in },
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        let devices = self.devices
        var tls: TLSConfiguration?
        if let identity = configuration.identity {
            tls = TLSConfiguration(
                identity: identity,
                minimumVersion: .v1_3,
                clientAuthentication: .init(required: true) { chain in
                    guard let leaf = chain.first, let pin = try? KeyPin(certificateDER: Data(leaf)) else {
                        return false
                    }
                    return devices.device(for: pin) != nil
                })
        }
        let listener = try TCPListener(configuration: .init(host: configuration.host, port: configuration.port), tls: tls)
        let router = try makeRouter()
        let stream = makeStreamUpgrade()
        let server = Server(listeners: [listener], protocols: [HTTP1()]) {
            stream
            router
        }
        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { try await server.run() }
            group.addTask {
                let addresses = try await server.waitUntilRunning()
                onListening(addresses.map { "\($0)" })
            }
            group.addTask {
                await shutdown()
                server.requestShutdown()
            }
        }
    }

    // MARK: - REST

    func makeRouter() throws -> Router {
        let provider = self.provider
        let info = configuration.info
        // Replaced by the device the TLS layer authenticated once PhotonHTTP exposes it.
        let client = ClientIdentity(deviceName: "paired device")
        return try Router {
            GET(BelfryPaths.info) { _, _ in
                try Self.json(info)
            }
            GET(BelfryPaths.terminals) { _, _ in
                try Self.json(await provider.terminals())
            }
            POST(BelfryPaths.terminals) { request, _ in
                let body = try await request.body.collect(upTo: 64 * 1024)
                let bytes = body.withReadableSpan { span in (0..<span.count).map { span[$0] } }
                guard let create = try? BelfryJSON.decoder().decode(CreateTerminalRequest.self, from: Data(bytes)) else {
                    return try Self.json(ErrorBody(error: "invalid request body"), status: .badRequest)
                }
                do {
                    return try Self.json(try await provider.create(create, for: client), status: .created)
                } catch {
                    return try Self.failure(error)
                }
            }
            POST("\(BelfryPaths.terminals)/:id/forget") { _, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id"), status: .badRequest)
                }
                do {
                    try await provider.forget(id, by: client)
                    return HTTPResponse(status: .noContent)
                } catch {
                    return try Self.failure(error)
                }
            }
            DELETE("\(BelfryPaths.terminals)/:id") { _, context in
                guard let id = context.params["id"] else {
                    return try Self.json(ErrorBody(error: "missing id"), status: .badRequest)
                }
                do {
                    try await provider.terminate(id, by: client)
                    return HTTPResponse(status: .noContent)
                } catch {
                    return try Self.failure(error)
                }
            }
        }
    }

    // MARK: - Streams

    func makeStreamUpgrade() -> WebSocketUpgrade {
        let provider = self.provider
        let client = ClientIdentity(deviceName: "paired device")
        return WebSocketUpgrade(path: BelfryPaths.stream) { socket, request in
            try await Self.serveStream(socket: socket, query: request.query, provider: provider, client: client)
        }
    }

    /// Runs one terminal stream on an accepted WebSocket: attach with the `terminal` and `role`
    /// query items, send the opening frames, then relay live frames out and checked client
    /// frames in until either side ends. Shared with the browser UI.
    public static func serveStream(socket: WebSocket, query: String, provider: any PTYProvider,
                                   client: ClientIdentity) async throws {
        let query = queryItems(query)
        guard let id = query["terminal"], let role = TerminalRole(rawValue: query["role"] ?? "observer") else {
            try await socket.close(code: .policyViolation, reason: "terminal and role required")
            return
        }
        let attachment: any TerminalAttachment
        do {
            attachment = try await provider.attach(id, role: role, for: client)
        } catch {
            try await socket.close(code: .policyViolation, reason: closeReason("\(error)"))
            return
        }
        do {
            try await relay(socket: socket, attachment: attachment)
        } catch {
            await attachment.detach()
            throw error
        }
        await attachment.detach()
    }

    private static func relay(socket: WebSocket, attachment: any TerminalAttachment) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for frame in openingFrames(for: attachment) {
                    try await socket.send(binary: ByteBuffer(bytes: frame.encoded()))
                }
                var last: StreamFrame?
                for await frame in attachment.frames where StreamGate.isLiveServerFrame(frame) {
                    try await socket.send(binary: ByteBuffer(bytes: frame.encoded()))
                    last = frame
                }
                // A stream that ends on an error (a client that fell behind, say) says why.
                if case .error(let message) = last {
                    try await socket.close(code: .tryAgainLater, reason: closeReason(message))
                } else {
                    try await socket.close()
                }
            }
            group.addTask {
                for await message in socket.messages {
                    guard case .binary(let buffer) = message else { continue }
                    let data = buffer.withReadableSpan { span in Data((0..<span.count).map { span[$0] }) }
                    guard let frame = try? StreamFrame(decoding: data) else {
                        try await socket.send(binary: ByteBuffer(bytes: StreamFrame.error("malformed frame").encoded()))
                        continue
                    }
                    switch StreamGate.check(frame, role: await attachment.role) {
                    case .forward: await attachment.receive(frame)
                    case .refuse(let reply): try await socket.send(binary: ByteBuffer(bytes: reply.encoded()))
                    }
                }
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    /// A WebSocket close reason fits in 123 UTF-8 bytes; a longer one makes `close` throw.
    public static func closeReason(_ text: String) -> String {
        var reason = ""
        for character in text {
            guard reason.utf8.count + String(character).utf8.count <= 123 else { break }
            reason.append(character)
        }
        return reason
    }

    // MARK: - Helpers

    static let replayChunkSize = 64 * 1024

    /// Replay in chunks, `.replayEnd`, then the grid: what every client gets before live frames.
    static func openingFrames(for attachment: any TerminalAttachment) -> [StreamFrame] {
        let replay = attachment.replay
        var frames: [StreamFrame] = stride(from: 0, to: replay.count, by: replayChunkSize).map { offset in
            let start = replay.startIndex + offset
            return .replay(Data(replay[start..<min(start + replayChunkSize, replay.endIndex)]))
        }
        frames.append(.replayEnd)
        frames.append(.geometry(attachment.grid))
        return frames
    }

    static func json(_ value: some Encodable, status: HTTPStatus = .ok) throws -> HTTPResponse {
        var headers = HTTPFields()
        headers.append(.contentType, "application/json")
        let data = try BelfryJSON.encoder().encode(value)
        return HTTPResponse(status: status, headers: headers, body: .bytes(ByteBuffer(bytes: data)))
    }

    /// The HTTP response for a provider error. Never 403 (see the comment inside).
    public static func failure(_ error: any Error) throws -> HTTPResponse {
        switch error as? PTYProviderError {
        case .notFound(let id): try json(ErrorBody(error: "no terminal \(id)"), status: HTTPStatus(code: 404))
        // Never 403: over a client-certificate connection, Apple's URL loading reports any 403
        // as NSURLErrorClientCertificateRequired (-1206) and drops the body.
        case .notPermitted(let why): try json(ErrorBody(error: "not permitted: \(why)"), status: HTTPStatus(code: 409))
        case .conflict(let why): try json(ErrorBody(error: why), status: HTTPStatus(code: 409))
        case .spawnFailed(let why): try json(ErrorBody(error: why), status: HTTPStatus(code: 500))
        case nil: try json(ErrorBody(error: "\(error)"), status: HTTPStatus(code: 500))
        }
    }

    static func queryItems(_ query: String) -> [String: String] {
        var items: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard let key = parts.first?.removingPercentEncoding else { continue }
            items[key] = parts.count > 1 ? parts[1].removingPercentEncoding : ""
        }
        return items
    }
}
