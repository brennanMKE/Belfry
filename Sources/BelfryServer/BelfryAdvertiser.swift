// BelfryAdvertiser.swift

#if canImport(dnssd)
import BelfryProtocol
import dnssd
import Foundation
#if canImport(os)
import os
#endif

/// Advertises a running Belfry server as `_belfry._tcp` on its port, with the protocol range
/// key-hash prefix and variant in TXT (`BelfryServiceTXT`). Registration only; it opens no socket.
/// Advertising tells peers where to look, nothing more: they still need a paired `KeyPin`.
public final class BelfryAdvertiser: Sendable {
    public struct Registration: Sendable, Hashable {
        /// The name actually registered; mDNSResponder renames on a conflict.
        public var name: String
        public var domain: String
    }

    public enum Error: Swift.Error, Equatable {
        case dnsService(Int32)
        case alreadyStarted
        case stopped
    }

    private let state: AdvertiserState

    /// `name` nil uses the Mac's computer name.
    public init(info: ServerInfo, port: UInt16, name: String? = nil, variant: BelfryVariant = .prod,
                scope: DiscoveryScope = .allInterfaces) {
        state = AdvertiserState(txt: BelfryServiceTXT(info: info, variant: variant), port: port, name: name,
                                interfaceIndex: scope == .localOnly ? UInt32.max : 0)
    }

    deinit {
        let state = state
        state.queue.async { state.stop() }
    }

    /// Registers the service and returns once mDNSResponder has accepted it.
    @discardableResult
    public func start() async throws -> Registration {
        let state = state
        return try await withCheckedThrowingContinuation { continuation in
            state.queue.async { state.start(continuation) }
        }
    }

    /// Withdraws the service; peers browsing see it lost.
    public func stop() {
        let state = state
        state.queue.async { state.stop() }
    }
}

/// Lives on `queue`; every dnssd call and callback happens there.
private final class AdvertiserState: @unchecked Sendable {
    let queue = DispatchQueue(label: "Belfry.BelfryAdvertiser")
    let txt: BelfryServiceTXT
    let port: UInt16
    let name: String?
    let interfaceIndex: UInt32
    private var ref: DNSServiceRef?
    private var retained: Unmanaged<AdvertiserState>?
    private var pending: CheckedContinuation<BelfryAdvertiser.Registration, Error>?
    private static var logger: Logger { BelfryLogging.logger("Discovery") }

    init(txt: BelfryServiceTXT, port: UInt16, name: String?, interfaceIndex: UInt32) {
        self.txt = txt
        self.port = port
        self.name = name
        self.interfaceIndex = interfaceIndex
    }

    func start(_ continuation: CheckedContinuation<BelfryAdvertiser.Registration, Error>) {
        guard ref == nil, pending == nil else {
            continuation.resume(throwing: BelfryAdvertiser.Error.alreadyStarted)
            return
        }
        let context = Unmanaged.passRetained(self)
        let record = txt.recordData
        var ref: DNSServiceRef?
        let error = record.withUnsafeBytes { bytes in
            DNSServiceRegister(&ref, 0, interfaceIndex, name, BelfryDiscovery.serviceType, nil, nil, port.bigEndian,
                               UInt16(bytes.count), bytes.baseAddress, { _, _, error, name, _, domain, context in
                guard let context else { return }
                let state = Unmanaged<AdvertiserState>.fromOpaque(context).takeUnretainedValue()
                state.registered(error: error, name: name.map { String(cString: $0) },
                                 domain: domain.map { String(cString: $0) })
            }, context.toOpaque())
        }
        guard error == kDNSServiceErr_NoError, let ref else {
            context.release()
            Self.logger.error("register failed: \(error, privacy: .public)")
            continuation.resume(throwing: BelfryAdvertiser.Error.dnsService(error))
            return
        }
        self.ref = ref
        retained = context
        pending = continuation
        DNSServiceSetDispatchQueue(ref, queue)
    }

    private func registered(error: DNSServiceErrorType, name: String?, domain: String?) {
        guard error == kDNSServiceErr_NoError, let name, let domain else {
            Self.logger.error("registration failed: \(error, privacy: .public)")
            pending?.resume(throwing: BelfryAdvertiser.Error.dnsService(error))
            pending = nil
            stop()
            return
        }
        Self.logger.notice("advertising \(name, privacy: .public) on port \(self.port, privacy: .public)")
        pending?.resume(returning: BelfryAdvertiser.Registration(name: name, domain: domain))
        pending = nil
    }

    func stop() {
        pending?.resume(throwing: BelfryAdvertiser.Error.stopped)
        pending = nil
        if let ref {
            DNSServiceRefDeallocate(ref)
            self.ref = nil
        }
        retained?.release()
        retained = nil
    }
}
#endif
