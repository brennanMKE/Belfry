// TCPRelay.swift

import BelfryProtocol
import HTTPCore
import NetworkTransport
import os
import Synchronization

/// Accepts on a BSD socket and copies bytes both ways to a listener on loopback.
///
/// A Network.framework listener on macOS sees connections that arrive over a Tailscale (utun)
/// interface, but the client's handshake never completes, so `BelfryServer` keeps its TLS
/// listener on loopback and puts this in front of it for every other interface. TLS stays end
/// to end: this sees only ciphertext, and key pinning is unchanged.
final class TCPRelay: Sendable {
    private static var logger: Logger { BelfryLogging.logger("relay") }
    private static let chunk = 64 * 1024

    let listener: BSDSocketListener
    let targetHost: String
    let targetPort: UInt16
    private let open = Mutex<(closed: Bool, connections: [ObjectIdentifier: BSDSocketTransport])>((false, [:]))

    init(host: String, port: UInt16, targetHost: String, targetPort: UInt16) throws {
        listener = try BSDSocketListener(configuration: .init(host: Self.bindHost(host), port: port))
        self.targetHost = targetHost
        self.targetPort = targetPort
    }

    /// `0.0.0.0` becomes `::`, which on macOS takes IPv4 too, so the tailnet's IPv6 address is
    /// reachable as well as its IPv4 one.
    static func bindHost(_ host: String) -> String {
        host == "0.0.0.0" ? "::" : host
    }

    /// Whether `host` is loopback only, so no relay is needed.
    static func isLoopback(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "::1" || host == "localhost"
    }

    /// Binds; returns the bound port.
    func start() async throws -> UInt16 {
        try await listener.start()
    }

    /// Relays connections until cancelled or closed.
    func run() async {
        await withDiscardingTaskGroup { group in
            do {
                for try await inbound in listener.connections {
                    group.addTask { await self.relay(inbound) }
                }
            } catch {
                if !Task.isCancelled {
                    Self.logger.error("relay stopped accepting: \(String(describing: error), privacy: .public)")
                }
            }
            group.cancelAll()
        }
    }

    /// Stops accepting and aborts every relayed connection.
    func close() async {
        let connections = open.withLock { state in
            state.closed = true
            defer { state.connections = [:] }
            return Array(state.connections.values)
        }
        await listener.close()
        for connection in connections { await connection.close(.abort) }
    }

    /// Tracks `connection` so `close()` can abort it; false (and aborts it) once closed.
    private func track(_ connection: BSDSocketTransport) async -> Bool {
        let tracked = open.withLock { state in
            if state.closed { return false }
            state.connections[ObjectIdentifier(connection)] = connection
            return true
        }
        if !tracked { await connection.close(.abort) }
        return tracked
    }

    private func untrack(_ connection: BSDSocketTransport) {
        _ = open.withLock { $0.connections.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    private func relay(_ inbound: BSDSocketTransport) async {
        guard await track(inbound) else { return }
        defer { untrack(inbound) }
        let outbound: BSDSocketTransport
        do {
            outbound = try await BSDSocketTransport.connect(host: targetHost, port: targetPort)
        } catch {
            Self.logger.error("relay can't reach the API listener: \(String(describing: error), privacy: .public)")
            await inbound.close(.abort)
            return
        }
        guard await track(outbound) else {
            await inbound.close(.abort)
            return
        }
        defer { untrack(outbound) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await Self.copy(from: inbound, to: outbound) }
            group.addTask { await Self.copy(from: outbound, to: inbound) }
            // Either side failing (not a clean end of stream) ends both.
            await group.next()
            await group.next()
        }
        await inbound.close(.normal)
        await outbound.close(.normal)
    }

    /// Copies until end of stream, then half-closes `destination`. On an error, aborts both.
    private static func copy(from source: BSDSocketTransport, to destination: BSDSocketTransport) async {
        var buffer = ByteBuffer(capacity: chunk)
        do {
            while true {
                buffer.clear()
                let count = try await source.receive(into: &buffer, maxLength: chunk)
                if count == 0 {
                    try await destination.send(ByteBuffer(), endOfStream: true)
                    return
                }
                try await destination.send(buffer, endOfStream: false)
            }
        } catch {
            await source.close(.abort)
            await destination.close(.abort)
        }
    }
}
