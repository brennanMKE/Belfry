// BelfryHost.swift

import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
import BelfryWeb
import Foundation
import os
import Synchronization

/// What one host serves, already resolved from its variant and options.
public struct HostConfiguration: Sendable {
    /// The paired-device API: mutual TLS, pairing, permissions, limits, optional account binding.
    public struct API: Sendable {
        /// Every interface by default: Tailscale Serve can't front it (it would end TLS and the
        /// client certificate), so peers reach this port directly.
        public var host: String
        /// 0 picks a free port (tests).
        public var port: UInt16
        public var keyProtection: FileDeviceKeyStore.Protection
        /// Nil serves every paired device; set, requests also need the owner's token.
        public var oidc: OIDCConfiguration?
        public var advertise: Bool
        public var advertiseScope: DiscoveryScope
        public var pairingLimits: PairingCoordinator.Limits
        /// Opens a pairing window as soon as the API listens.
        public var opensPairingAtStart: Bool

        public init(host: String = "0.0.0.0", port: UInt16, keyProtection: FileDeviceKeyStore.Protection = .preferSecureEnclave,
                    oidc: OIDCConfiguration? = nil, advertise: Bool = true, advertiseScope: DiscoveryScope = .allInterfaces,
                    pairingLimits: PairingCoordinator.Limits = PairingCoordinator.Limits(), opensPairingAtStart: Bool = false) {
            self.host = host
            self.port = port
            self.keyProtection = keyProtection
            self.oidc = oidc
            self.advertise = advertise
            self.advertiseScope = advertiseScope
            self.pairingLimits = pairingLimits
            self.opensPairingAtStart = opensPairingAtStart
        }
    }

    public var variant: BelfryVariant
    public var serverName: String
    public var data: URL
    public var socketPath: String
    public var webPort: UInt16
    /// The HTTPS port Tailscale Serve is expected on, for the status report; nil when local only.
    public var tailnetPort: UInt16?
    public var relyingParty: WebAuthnRelyingParty
    /// The tailnet login allowed into the browser UI; nil lets anyone on this Mac in (local only).
    public var owner: String?
    /// Nil serves no paired-device API.
    public var api: API?
    /// One set of limits for the whole host: the browser UI, the local tier and the API share
    /// one `TerminalLimiter`.
    public var limits: TerminalLimits
    /// `onChange` is set by the host (it writes `status.json`); `BELFRY_SOCKET` is added.
    public var shell: ShellProvider.Configuration

    public init(variant: BelfryVariant, serverName: String, data: URL, socketPath: String? = nil, webPort: UInt16,
                tailnetPort: UInt16? = nil, relyingParty: WebAuthnRelyingParty, owner: String?, api: API?,
                limits: TerminalLimits = TerminalLimits(), shell: ShellProvider.Configuration = .currentUser()) {
        self.tailnetPort = tailnetPort
        self.variant = variant
        self.serverName = serverName
        self.data = data
        self.socketPath = socketPath ?? BelfryVariant.socketPath(in: data)
        self.webPort = webPort
        self.relyingParty = relyingParty
        self.owner = owner
        self.api = api
        self.limits = limits
        self.shell = shell
    }
}

/// belfry-host's servers over one `ShellProvider`: the browser UI (loopback), the local tier
/// (Unix socket) and the paired-device API (mutual TLS), sharing one `TerminalLimiter`, plus the
/// Bonjour advertisement and the pairing window. Everything the executable does except parsing
/// flags and printing.
public final class BelfryHost: Sendable {
    public enum Event: Sendable {
        case ready(Ready)
        case advertised(BelfryAdvertiser.Registration)
        case advertiseFailed(String)
        case pairing(PairingCoordinator.Event)
    }

    public struct Ready: Sendable, Equatable {
        public var webAddresses: [String]
        public var socketPath: String
        /// The API's bound port; nil when it is off.
        public var apiPort: UInt16?
    }

    public let configuration: HostConfiguration
    public let provider: ShellProvider
    public let limiter: TerminalLimiter
    public let authenticator: WebAuthenticator
    public let web: BelfryWebServer
    public let local: BelfryLocalServer
    /// Nil when the API is off.
    public let api: BelfryServer?
    /// The API's pairing window; `belfry pair` reaches it through the local tier's admin routes.
    public var pairing: PairingCoordinator? { api?.pairing }
    public let identity: DeviceIdentity?
    /// How the device key is actually protected; nil when the API is off.
    public let keyProtection: DeviceKeyProtection?
    public let devices: (any PairedDeviceStore)?
    public let statusFile: TerminalStatusFile
    public let startedAt = Date()

    private let logger: Logger
    private let reporter: StatusReporter

    public init(configuration: HostConfiguration) throws {
        self.configuration = configuration
        let logger = BelfryLogging.logger("Host")
        self.logger = logger
        let data = configuration.data
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try BelfryLocalServer.prepareFolder((configuration.socketPath as NSString).deletingLastPathComponent)

        authenticator = try WebAuthenticator(configuration: .init(
            ownerLogin: configuration.owner, relyingParty: configuration.relyingParty, serverName: configuration.serverName,
            credentialsFile: data.appendingPathComponent("passkeys.json")))

        let statusFile = TerminalStatusFile(url: data.appendingPathComponent("status.json"))
        self.statusFile = statusFile
        var shell = configuration.shell
        shell.onChange = { terminals in
            do {
                try statusFile.write(terminals)
            } catch {
                logger.error("Can't write \(statusFile.url.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        shell.environment[BelfryEnvironment.socket] = configuration.socketPath
        provider = ShellProvider(configuration: shell)
        shell.onChange?([])

        let limiter = TerminalLimiter(limits: configuration.limits)
        self.limiter = limiter
        web = try BelfryWebServer(configuration: .init(host: "127.0.0.1", port: configuration.webPort, limits: configuration.limits),
                                  provider: provider, authenticator: authenticator, limiter: limiter)

        if let options = configuration.api {
            let key = try FileDeviceKeyStore(url: data.appendingPathComponent("device.key"),
                                             protection: options.keyProtection).loadOrCreate()
            let identity = try DeviceIdentity(privateKey: key.privateKey, name: configuration.serverName)
            let devices = try FilePairedDeviceStore(url: data.appendingPathComponent("paired-devices.json"))
            let account = try options.oidc.map {
                AccountBinding(configuration: $0, store: try FileAccountStore(url: data.appendingPathComponent("account.json")))
            }
            let info = ServerInfo(name: configuration.serverName, serverVersion: "belfry-host", keyHash: identity.pin.hex)
            let pairing = PairingCoordinator(serverName: configuration.serverName, serverPin: identity.pin, devices: devices,
                                             limits: options.pairingLimits)
            api = BelfryServer(configuration: try .init(host: options.host, port: options.port, identity: identity, info: info,
                                                        limits: configuration.limits),
                               provider: provider, devices: devices, pairing: pairing, account: account, limiter: limiter)
            self.identity = identity
            self.keyProtection = key.protection
            self.devices = devices
        } else {
            api = nil
            identity = nil
            keyProtection = nil
            devices = nil
        }

        let report = StatusReporter(configuration: configuration, startedAt: startedAt, provider: provider, limiter: limiter,
                                    api: api, identity: identity, keyProtection: keyProtection)
        reporter = report
        local = BelfryLocalServer(
            configuration: .init(socketPath: configuration.socketPath,
                                 info: ServerInfo(name: configuration.serverName, serverVersion: "belfry-host",
                                                  keyHash: identity?.pin.hex ?? ""),
                                 limits: configuration.limits, status: { await report.report() }),
            provider: provider, limiter: limiter, api: api)
    }

    /// What `GET /v1/local/status` answers.
    public func statusReport() async -> BelfryStatusReport {
        await reporter.report()
    }

    /// Runs every server until `shutdown` returns or one of them fails, then stops the rest and
    /// removes `status.json`. `onEvent` gets `.ready` once all are listening.
    public func run(onEvent: @escaping @Sendable (Event) -> Void = { _ in },
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        let stop = StopSignal()
        let watcher = Task {
            await shutdown()
            stop.fire()
        }
        var pairingEvents: Task<Void, Never>?
        if let pairing {
            let events = await pairing.events()
            pairingEvents = Task {
                for await event in events { onEvent(.pairing(event)) }
            }
        }
        let advertiser = Mutex<BelfryAdvertiser?>(nil)
        let reporter = self.reporter
        let started = LogText.started(variant: configuration.variant.rawValue, version: BelfryVersion.string,
                                      pinHex: identity?.pin.hex, paired: devices?.all().count)
        let logger = self.logger
        let ready = ReadyCollector(socketPath: configuration.socketPath, expectsAPI: api != nil) { ready in
            reporter.listening.withLock { $0 = ready }
            logger.notice("\(started, privacy: .public); web \(ready.webAddresses.joined(separator: ", "), privacy: .public), api \(ready.apiPort.map(String.init) ?? "off", privacy: .public), socket \(ready.socketPath, privacy: .public)")
            onEvent(.ready(ready))
        }
        defer {
            watcher.cancel()
            pairingEvents?.cancel()
            advertiser.withLock { $0?.stop() }
            statusFile.remove()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            let local = self.local
            group.addTask {
                do {
                    try await local.run(onListening: { _ in ready.localListening() }, until: { await stop.wait() })
                } catch {
                    stop.fire()
                    throw error
                }
            }
            let web = self.web
            group.addTask {
                do {
                    try await web.run(onListening: { ready.webListening($0) }, until: { await stop.wait() })
                } catch {
                    stop.fire()
                    throw error
                }
            }
            if let api, let options = configuration.api {
                let name = configuration.serverName
                let variant = configuration.variant
                let logger = self.logger
                group.addTask {
                    do {
                        try await api.run(onListening: { addresses in
                            let port = addresses.first.flatMap { $0.split(separator: ":").last.flatMap { UInt16($0) } } ?? 0
                            if options.advertise {
                                let started = BelfryAdvertiser(info: api.configuration.info, port: port, name: name,
                                                               variant: variant, scope: options.advertiseScope)
                                advertiser.withLock { $0 = started }
                                Task {
                                    do {
                                        onEvent(.advertised(try await started.start()))
                                    } catch {
                                        logger.error("Bonjour advertising failed: \(String(describing: error), privacy: .public)")
                                        onEvent(.advertiseFailed("\(error)"))
                                    }
                                }
                            }
                            Task {
                                if options.opensPairingAtStart { await api.pairing?.open() }
                                ready.apiListening(port)
                            }
                        }, until: { await stop.wait() })
                    } catch {
                        stop.fire()
                        throw error
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}

/// Builds the status report from the host's parts (no secrets: names, counts, ports, pin prefixes).
final class StatusReporter: Sendable {
    let configuration: HostConfiguration
    let startedAt: Date
    let provider: ShellProvider
    let limiter: TerminalLimiter
    let api: BelfryServer?
    let identity: DeviceIdentity?
    let keyProtection: DeviceKeyProtection?
    let listening = Mutex<BelfryHost.Ready?>(nil)

    init(configuration: HostConfiguration, startedAt: Date, provider: ShellProvider, limiter: TerminalLimiter, api: BelfryServer?,
         identity: DeviceIdentity?, keyProtection: DeviceKeyProtection?) {
        self.configuration = configuration
        self.startedAt = startedAt
        self.provider = provider
        self.limiter = limiter
        self.api = api
        self.identity = identity
        self.keyProtection = keyProtection
    }

    func report() async -> BelfryStatusReport {
        let ready = listening.withLock { $0 }
        let terminals = await provider.terminals()
        let limits = limiter.limits
        let prefix = LogText.pinPrefixLength
        let webPort = ready?.webAddresses.first.flatMap { $0.split(separator: ":").last.flatMap { UInt16($0) } }
        var pairing: BelfryStatusReport.Pairing?
        if let coordinator = api?.pairing {
            pairing = .init(open: await coordinator.isOpen, expiresAt: await coordinator.windowExpiresAt,
                            waiting: await coordinator.requests.count)
        }
        let devices = api?.devices.all().sorted { $0.pairedAt < $1.pairedAt }.map {
            BelfryStatusReport.Device(name: $0.name, pinPrefix: String($0.pin.hex.prefix(prefix)), permissions: $0.permissions.names,
                                      pairedAt: $0.pairedAt, lastConnectedAt: $0.lastConnectedAt)
        }
        let account = api?.account.map {
            BelfryStatusReport.Account(enabled: true, issuer: $0.configuration.issuer, ownerBound: $0.owner != nil)
        } ?? BelfryStatusReport.Account(enabled: false)
        return BelfryStatusReport(
            variant: configuration.variant.rawValue, name: configuration.serverName, pid: getpid(), startedAt: startedAt,
            uptimeSeconds: max(0, Int(Date().timeIntervalSince(startedAt))),
            ports: .init(web: webPort ?? configuration.webPort, tailnet: configuration.tailnetPort,
                         api: api == nil ? nil : (ready?.apiPort ?? configuration.api?.port), socket: configuration.socketPath),
            key: identity.map { .init(pinPrefix: String($0.pin.hex.prefix(prefix)), protection: (keyProtection ?? .software).rawValue) },
            terminals: .init(counting: terminals),
            limits: .init(server: ServerUsage(active: terminals.count(where: { $0.state == .running }), limit: limits.activeServer),
                          activePerCreator: limits.activePerCreator, agentPerCreator: limits.agentPerCreator,
                          createsPerMinute: limits.createRate.perMinute, serverCreatesPerMinute: limits.serverCreateRate.perMinute,
                          observersPerTerminal: limits.maxObservers),
            devices: devices, pairing: pairing, account: account)
    }
}

/// Fires once; every `wait` returns after that.
final class StopSignal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func fire() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.fired else { return [] }
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

/// Calls `onReady` once every server has reported that it listens.
final class ReadyCollector: Sendable {
    private struct State {
        var web: [String]?
        var local = false
        var api: UInt16?
        var reported = false
    }

    private let state = Mutex(State())
    private let socketPath: String
    private let expectsAPI: Bool
    private let onReady: @Sendable (BelfryHost.Ready) -> Void

    init(socketPath: String, expectsAPI: Bool, onReady: @escaping @Sendable (BelfryHost.Ready) -> Void) {
        self.socketPath = socketPath
        self.expectsAPI = expectsAPI
        self.onReady = onReady
    }

    func webListening(_ addresses: [String]) { update { $0.web = addresses } }
    func localListening() { update { $0.local = true } }
    func apiListening(_ port: UInt16) { update { $0.api = port } }

    private func update(_ change: (inout State) -> Void) {
        let ready = state.withLock { state -> BelfryHost.Ready? in
            change(&state)
            guard !state.reported, let web = state.web, state.local, !expectsAPI || state.api != nil else { return nil }
            state.reported = true
            return BelfryHost.Ready(webAddresses: web, socketPath: socketPath, apiPort: state.api)
        }
        if let ready { onReady(ready) }
    }
}
