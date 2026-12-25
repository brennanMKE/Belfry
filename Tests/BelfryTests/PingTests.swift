// PingTests.swift

#if os(macOS)
@testable import BelfryClient
import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import CryptoKit
import Foundation
import Network
import Synchronization
import Testing

/// `BelfryStream.ping()` and `BelfryDataConnection.ping()` (issues 0227, 0228): each ping resumes
/// once, and ends on cancellation, close or the end of the stream instead of waiting on a frozen
/// server.
@Suite(.timeLimit(.minutes(1))) struct PingTests {
    struct Late: Error {}

    // MARK: - The once-only helpers

    @Test func onceContinuationIgnoresEveryResumeAfterTheFirst() async throws {
        let resumed = Mutex<[Bool]>([])
        let value = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
            let once = OnceContinuation(continuation)
            let results = [once.resume(returning: 1), once.resume(returning: 2), once.resume(throwing: Late())]
            resumed.withLock { $0 = results }
        }
        #expect(value == 1)
        #expect(resumed.withLock { $0 } == [true, false, false])
    }

    @Test func aPongHandlerThatRunsTwiceResumesThePingOnce() async throws {
        let waiters = PingWaiters()
        try await waiters.ping { pong in
            pong(nil)
            pong(Late())
            pong(nil)
        }
        await #expect(throws: Late.self) {
            try await waiters.ping { pong in
                pong(Late())
                pong(nil)
            }
        }
        #expect(waiters.openCount == 0)
    }

    @Test func endedWaitersRefuseNewPingsWithoutSending() async throws {
        let waiters = PingWaiters()
        waiters.end(BelfryStreamClosed())
        waiters.end(Late())
        await #expect(throws: BelfryStreamClosed()) {
            try await waiters.ping { _ in Issue.record("sent a ping after the end") }
        }
    }

    // MARK: - BelfryDataConnection

    let hello = DataHello(epoch: "e1", capabilities: ["fake/1"], limits: .standard)

    func connect() async throws -> (BelfryDataConnection, FakeDataSocket) {
        let socket = FakeDataSocket()
        let core = DataConnectionCore(socket: socket)
        try socket.push(.hello(hello))
        let hello = try await core.start()
        return (BelfryDataConnection(hello: hello, core: core, owner: socket), socket)
    }

    @Test func dataPingReturnsOnceWhenThePongHandlerRunsTwice() async throws {
        let (connection, socket) = try await connect()
        async let ping: Void = connection.ping()
        await socket.pinged()
        socket.answerPing(nil, times: 2)
        try await ping
        #expect(connection.core.pings.openCount == 0)
        connection.close()
    }

    @Test func dataPingToAServerThatNeverAnswersThrowsOnClose() async throws {
        let (connection, socket) = try await connect()
        let ping = Task { try await connection.ping() }
        await socket.pinged()
        connection.close()
        await #expect(throws: BelfryDataError.disconnected(.closed)) { try await ping.value }
        // URLSession's late answer, twice, changes nothing.
        socket.answerPing(Late(), times: 2)
        await #expect(throws: BelfryDataError.disconnected(.closed)) { try await connection.ping() }
        #expect(await connection.ended() == .closed)
    }

    @Test func dataPingThrowsWhenTheConnectionEnds() async throws {
        let (connection, socket) = try await connect()
        let ping = Task { try await connection.ping() }
        await socket.pinged()
        socket.close(code: 1011, reason: "")
        let end = await connection.ended()
        await #expect(throws: BelfryDataError.disconnected(end)) { try await ping.value }
    }

    @Test func cancellingTheCallerEndsAnOpenDataPing() async throws {
        let (connection, socket) = try await connect()
        let ping = Task { try await connection.ping() }
        await socket.pinged()
        ping.cancel()
        await #expect(throws: CancellationError.self) { try await ping.value }
        socket.answerPing(nil, times: 2)

        // The connection goes on: the next ping is answered.
        async let next: Void = connection.ping()
        await socket.pinged()
        socket.answerPing()
        try await next
        #expect(connection.end == nil)
        connection.close()
    }

    // MARK: - BelfryStream

    @Test func streamPingReturnsWhenTheServerAnswers() async throws {
        let book = try DeviceIdentity.ephemeral(name: "book")
        try await LoopbackServer.with(pairedClients: [book]) { server in
            let client = server.client(book)
            let created = try await client.create(CreateTerminalRequest(command: "echo"))
            let stream = client.stream(created.id, role: .controller)
            let frames = FrameReader(stream)
            #expect(try await frames.next() == .geometry(TerminalGrid(columns: 80, rows: 24)))
            try await stream.ping()
            try await stream.ping()
            stream.close()
            await #expect(throws: BelfryStreamClosed()) { try await stream.ping() }
        }
    }

    @Test func streamPingToAServerThatNeverAnswersThrowsOnClose() async throws {
        try await SilentWebSocketPeer.with { peer, stream in
            let ping = Task { try await stream.ping() }
            await peer.pinged()
            stream.close()
            await #expect(throws: BelfryStreamClosed()) { try await ping.value }
            await #expect(throws: BelfryStreamClosed()) { try await stream.ping() }
            #expect(stream.pings.openCount == 0)
        }
    }

    @Test func cancellingTheCallerEndsAnOpenStreamPing() async throws {
        try await SilentWebSocketPeer.with { peer, stream in
            let ping = Task { try await stream.ping() }
            await peer.pinged()
            ping.cancel()
            await #expect(throws: CancellationError.self) { try await ping.value }
            #expect(stream.pings.openCount == 0)

            // The stream is still open: the next ping goes out too.
            let next = Task { try await stream.ping() }
            await peer.pinged()
            stream.close()
            await #expect(throws: BelfryStreamClosed()) { try await next.value }
        }
    }

    @Test func streamPingThrowsWhenTheStreamEnds() async throws {
        try await SilentWebSocketPeer.with { peer, stream in
            let ping = Task { try await stream.ping() }
            await peer.pinged()
            peer.dropConnections()
            await #expect(throws: (any Error).self) {
                for try await _ in stream.frames {}
            }
            let error = await #expect(throws: (any Error).self) { try await ping.value }
            #expect(!(error is CancellationError) && !(error is BelfryStreamClosed))
            await #expect(throws: (any Error).self) { try await stream.ping() }
            #expect(stream.pings.openCount == 0)
        }
    }
}

/// A WebSocket peer on loopback that completes the handshake and then never writes again, so a
/// ping it is sent is never answered, like a frozen server's. It reports each ping it reads.
final class SilentWebSocketPeer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "SilentWebSocketPeer")
    private var connections: [NWConnection] = []
    private let pingSink: AsyncStream<Void>.Continuation
    private var pingIterator: AsyncStream<Void>.Iterator

    private init(listener: NWListener) {
        self.listener = listener
        let (pings, pingSink) = AsyncStream<Void>.makeStream()
        self.pingSink = pingSink
        pingIterator = pings.makeAsyncIterator()
    }

    /// A peer and a `BelfryStream` connected to it, both closed after `body`.
    static func with(_ body: (SilentWebSocketPeer, BelfryStream) async throws -> Void) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let peer = SilentWebSocketPeer(listener: try NWListener(using: parameters))
        let port = try await peer.start()
        let session = URLSession(configuration: .ephemeral)
        let url = URL(string: "ws://127.0.0.1:\(port)/v1/stream")!
        let stream = BelfryStream(open: { session.webSocketTask(with: url) })
        defer {
            stream.close()
            session.invalidateAndCancel()
            peer.stop()
        }
        try await body(peer, stream)
    }

    /// Returns once the peer has read a ping.
    func pinged() async {
        _ = await pingIterator.next()
    }

    /// Drops every connection without a close frame, as a network cut would.
    func dropConnections() {
        queue.sync {
            for connection in connections { connection.cancel() }
            connections.removeAll()
        }
    }

    private func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connections.append(connection)
            connection.start(queue: queue)
            readHandshake(connection, buffer: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let once = OnceContinuation(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: ())
                case .failed(let error): once.resume(throwing: error)
                case .cancelled: once.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return try #require(listener.port?.rawValue)
    }

    private func stop() {
        dropConnections()
        listener.cancel()
        pingSink.finish()
    }

    private func readHandshake(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if error == nil, !isComplete { readHandshake(connection, buffer: buffer) }
                return
            }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            let key = head.split(separator: "\r\n").lazy
                .compactMap { line -> Substring? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "sec-websocket-key" else { return nil }
                    return parts[1].drop { $0 == " " }
                }.first ?? ""
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .idempotent)
            readFrames(connection, buffer: Data(buffer[end.upperBound...]))
        }
    }

    /// Reads frames and reports pings; never answers anything.
    private func readFrames(_ connection: NWConnection, buffer: Data) {
        var buffer = buffer
        while let (opcode, length) = Self.frame(at: buffer) {
            if opcode == 0x9 { pingSink.yield() }
            buffer = Data(buffer.dropFirst(length))
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self, buffer] data, _, _, error in
            guard let data, !data.isEmpty, error == nil else { return }
            readFrames(connection, buffer: buffer + data)
        }
    }

    /// The opcode and whole length of the frame at the start of `buffer`, nil until it is all there.
    private static func frame(at buffer: Data) -> (opcode: UInt8, length: Int)? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        var header = 2
        var payload = Int(bytes[1] & 0x7F)
        if payload == 126 {
            guard bytes.count >= 4 else { return nil }
            payload = Int(bytes[2]) << 8 | Int(bytes[3])
            header = 4
        } else if payload == 127 {
            guard bytes.count >= 10 else { return nil }
            payload = bytes[2..<10].reduce(0) { $0 << 8 | Int($1) }
            header = 10
        }
        if bytes[1] & 0x80 != 0 { header += 4 }
        guard bytes.count >= header + payload else { return nil }
        return (bytes[0] & 0x0F, header + payload)
    }
}
#endif
