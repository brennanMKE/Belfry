// TCPRelay.swift

#if canImport(Network)
import BelfryProtocol
import Darwin
import HTTPCore
import NetworkTransport
#if canImport(os)
import os
#endif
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

    /// How many ports a relay on port 0 tries before giving up (see ``start()``).
    static let bindAttempts = 8

    let listener: BSDSocketListener
    let bindsWildcard: Bool
    let targetHost: String
    let targetPort: UInt16
    private let open = Mutex<(closed: Bool, connections: [ObjectIdentifier: BSDSocketTransport])>((false, [:]))

    init(host: String, port: UInt16, targetHost: String, targetPort: UInt16) throws {
        listener = try BSDSocketListener(configuration: .init(host: Self.bindHost(host), port: port))
        bindsWildcard = Self.bindHost(host) == "::"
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

    /// Binds; returns the bound port. On the wildcard address it throws
    /// `TransportError.failed(code: EADDRINUSE)` (and closes) when another socket already holds
    /// the port on 127.0.0.1 or ::1. Darwin lets `[::]:port` bind next to such a socket, and even
    /// picks its port for port 0 (an IPv6 wildcard's ephemeral pick skips only IPv6 sockets), but
    /// connections to loopback then reach that other socket, not this relay.
    func start() async throws -> UInt16 {
        let port = try await listener.start()
        if bindsWildcard, !Self.loopbackIsFree(port) {
            await listener.close()
            throw TransportError.failed(code: EADDRINUSE)
        }
        return port
    }

    /// Whether no other socket holds `port` on 127.0.0.1 or ::1. A bind with `SO_REUSEADDR` (and
    /// not `SO_REUSEPORT`) succeeds next to this relay's wildcard socket, and fails with
    /// `EADDRINUSE` next to another socket on that exact address.
    static func loopbackIsFree(_ port: UInt16) -> Bool {
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_port = port.bigEndian
        v4.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_port = port.bigEndian
        v6.sin6_addr = in6addr_loopback
        return probeIsFree(&v4, family: AF_INET) && probeIsFree(&v6, family: AF_INET6)
    }

    private static func probeIsFree<Address>(_ address: inout Address, family: Int32) -> Bool {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<Address>.size)) }
        }
        return bound == 0 || errno != EADDRINUSE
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
#endif
