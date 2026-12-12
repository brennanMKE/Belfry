// Discovery.swift

#if canImport(Security)
import BelfryIdentity
import BelfryProtocol
import dnssd
import Foundation
#if canImport(os)
import os
#endif

/// A place a Belfry server might be listening. Discovery is never trust: connect with the
/// `KeyPin` of a server you paired with (or pair with it), and the TLS handshake decides.
public struct DiscoveredServer: Sendable, Hashable {
    public enum Source: Sendable, Hashable {
        /// Advertised over Bonjour as `name` in `domain` (usually `local.`).
        case bonjour(name: String, domain: String)
        /// A peer from `tailscale status`, owned by `login`.
        case tailnet(login: String?)
    }

    public var name: String
    public var host: String
    public var port: UInt16
    public var source: Source
    /// The Bonjour TXT record; nil for tailnet candidates and for a malformed record.
    public var txt: BelfryServiceTXT?

    public init(name: String, host: String, port: UInt16, source: Source, txt: BelfryServiceTXT?) {
        self.name = name
        self.host = host
        self.port = port
        self.source = source
        self.txt = txt
    }

    /// `https://host:port`, for `BelfryClient(baseURL:serverPin:identity:)` or `BelfryPINPairing`.
    public var baseURL: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host.contains(":") ? "[\(host)]" : host
        components.port = Int(port)
        return components.url ?? URL(string: "https://localhost")!
    }

    /// The paired servers this could be, best guess first. With a TXT record, only those whose
    /// pin starts with its key-hash prefix; without one (tailnet), all of them. A hint for which
    /// pin to try, never a substitute for the handshake checking it.
    public func possibleMatches(in paired: [PairedDevice]) -> [PairedDevice] {
        guard let txt else { return paired }
        return paired.filter { txt.mayMatch(keyHash: $0.pin.hex) }
    }
}

extension DiscoveryScope {
    var interfaceIndex: UInt32 {
        switch self {
        case .allInterfaces: 0
        case .localOnly: UInt32.max
        }
    }
}

/// Browses for `_belfry._tcp` and resolves each service to a host, port and TXT record.
public enum BelfryBrowser {
    public enum Event: Sendable, Hashable {
        case found(DiscoveredServer)
        case lost(name: String, domain: String)
    }

    public enum Error: Swift.Error, Equatable {
        case dnsService(Int32)
    }

    /// Browsing starts now and stops when the stream's consumer stops iterating. A service seen
    /// on several interfaces is reported once, and lost when it is gone from all of them. The
    /// stream finishes with an error if mDNSResponder fails.
    public static func browse(scope: DiscoveryScope = .allInterfaces) -> AsyncThrowingStream<Event, Swift.Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Event.self)
        let browser = BrowserState(scope: scope, continuation: continuation)
        browser.queue.async { browser.start() }
        continuation.onTermination = { _ in browser.queue.async { browser.stop() } }
        return stream
    }
}

/// Lives on `queue`; every dnssd call and callback happens there.
private final class BrowserState: @unchecked Sendable {
    let queue = DispatchQueue(label: "Belfry.BelfryBrowser")
    let scope: DiscoveryScope
    let continuation: AsyncThrowingStream<BelfryBrowser.Event, Error>.Continuation
    private var browseRef: DNSServiceRef?
    private var services: [ServiceKey: Service] = [:]
    private var retained: Unmanaged<BrowserState>?
    private static var logger: Logger { BelfryLogging.logger("Discovery") }

    struct ServiceKey: Hashable {
        var name: String
        var domain: String
    }

    final class Service {
        let key: ServiceKey
        unowned let browser: BrowserState
        var interfaces: Set<UInt32> = []
        var resolveRef: DNSServiceRef?
        var resolved = false

        init(key: ServiceKey, browser: BrowserState) {
            self.key = key
            self.browser = browser
        }
    }

    init(scope: DiscoveryScope, continuation: AsyncThrowingStream<BelfryBrowser.Event, Error>.Continuation) {
        self.scope = scope
        self.continuation = continuation
    }

    func start() {
        let context = Unmanaged.passRetained(self)
        retained = context
        var ref: DNSServiceRef?
        let error = DNSServiceBrowse(&ref, 0, scope.interfaceIndex, BelfryDiscovery.serviceType, nil, { _, flags, interface, error, name, _, domain, context in
            guard let context else { return }
            let browser = Unmanaged<BrowserState>.fromOpaque(context).takeUnretainedValue()
            guard error == kDNSServiceErr_NoError else {
                browser.fail(error)
                return
            }
            guard let name, let domain else { return }
            browser.browsed(name: String(cString: name), domain: String(cString: domain), interface: interface,
                            added: flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0)
        }, context.toOpaque())
        guard error == kDNSServiceErr_NoError, let ref else {
            fail(error)
            return
        }
        browseRef = ref
        DNSServiceSetDispatchQueue(ref, queue)
    }

    func stop() {
        for service in services.values { cancelResolve(service) }
        services.removeAll()
        if let browseRef {
            DNSServiceRefDeallocate(browseRef)
            self.browseRef = nil
        }
        retained?.release()
        retained = nil
    }

    private func fail(_ error: DNSServiceErrorType) {
        Self.logger.error("browse failed: \(error, privacy: .public)")
        continuation.finish(throwing: BelfryBrowser.Error.dnsService(error))
        stop()
    }

    private func browsed(name: String, domain: String, interface: UInt32, added: Bool) {
        let key = ServiceKey(name: name, domain: domain)
        if added {
            let service = services[key] ?? Service(key: key, browser: self)
            services[key] = service
            service.interfaces.insert(interface)
            if !service.resolved && service.resolveRef == nil { resolve(service, interface: interface) }
        } else if let service = services[key] {
            service.interfaces.remove(interface)
            guard service.interfaces.isEmpty else { return }
            cancelResolve(service)
            services[key] = nil
            if service.resolved { continuation.yield(.lost(name: name, domain: domain)) }
        }
    }

    private func resolve(_ service: Service, interface: UInt32) {
        var ref: DNSServiceRef?
        let context = Unmanaged.passUnretained(service).toOpaque()
        let error = DNSServiceResolve(&ref, 0, interface, service.key.name, BelfryDiscovery.serviceType, service.key.domain, { _, _, _, error, _, host, port, txtLength, txt, context in
            guard let context else { return }
            let service = Unmanaged<BrowserState.Service>.fromOpaque(context).takeUnretainedValue()
            let record = txt.map { Data(bytes: $0, count: Int(txtLength)) } ?? Data()
            service.browser.resolved(service, error: error, host: host.map { String(cString: $0) },
                                     port: UInt16(bigEndian: port), txt: record)
        }, context)
        guard error == kDNSServiceErr_NoError, let ref else {
            Self.logger.error("resolve failed: \(error, privacy: .public)")
            return
        }
        service.resolveRef = ref
        DNSServiceSetDispatchQueue(ref, queue)
    }

    private func resolved(_ service: Service, error: DNSServiceErrorType, host: String?, port: UInt16, txt: Data) {
        cancelResolve(service)
        guard error == kDNSServiceErr_NoError, let host, services[service.key] === service else { return }
        service.resolved = true
        let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
        continuation.yield(.found(DiscoveredServer(
            name: service.key.name, host: trimmed, port: port,
            source: .bonjour(name: service.key.name, domain: service.key.domain),
            txt: BelfryServiceTXT(recordData: txt))))
    }

    private func cancelResolve(_ service: Service) {
        if let ref = service.resolveRef {
            DNSServiceRefDeallocate(ref)
            service.resolveRef = nil
        }
    }
}
#endif
