// BelfryHost.swift

import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
import BelfrySystem
import BelfryWeb
import Foundation
#if canImport(os)
import os
#endif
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
        /// Where the device key comes from; nil is `device.key` in the data folder, with `keyProtection`.
        public var keyStore: (any DeviceKeyStore)?
        /// The first window's PIN (`PairingCoordinator.init(presetPIN:)`); only the test server sets it.
        public var presetPIN: String?
        /// More preset PINs after `presetPIN`, one device each (`PairingCoordinator.init(presetPINs:)`);
        /// only the test server sets them (`--devices`, issue 0219).
        public var presetPINs: [String]
        /// What a newly paired device gets (`PairingCoordinator.init(newDevicePermissions:)`); nil is
        /// `.standard`. Only the test server sets it (`--permissions`, issue 0217).
        public var pairedDevicePermissions: DevicePermissions?

        public init(host: String = "0.0.0.0", port: UInt16, keyProtection: FileDeviceKeyStore.Protection = .preferSecureEnclave,
                    oidc: OIDCConfiguration? = nil, advertise: Bool = true, advertiseScope: DiscoveryScope = .allInterfaces,
                    pairingLimits: PairingCoordinator.Limits = PairingCoordinator.Limits(), opensPairingAtStart: Bool = false,
                    keyStore: (any DeviceKeyStore)? = nil, presetPIN: String? = nil, pairedDevicePermissions: DevicePermissions? = nil,
                    presetPINs: [String] = []) {
            self.keyStore = keyStore
            self.presetPIN = presetPIN
            self.presetPINs = presetPINs
            self.pairedDevicePermissions = pairedDevicePermissions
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

    /// The executable's build (`belfry-host-beta` is `.beta`): what a hand-off's binary must be.
    public var variant: BelfryVariant
    /// The `BelfryInstance` tag it serves (issue 0096); `variant`'s own by default.
    public var instance: String
    /// Where it writes `running.json` while it listens; nil writes none (tests).
    public var registry: BelfryInstanceRegistry?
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
    /// Serves the browser UI on loopback; off by default on Linux, where it isn't served yet.
    public var servesWeb: Bool
    /// One set of limits for the whole host: the browser UI, the local tier and the API share
    /// one `TerminalLimiter`.
    public var limits: TerminalLimits
    /// `onChange` is set by the host (it writes `status.json`); `BELFRY_SOCKET` is added.
    public var shell: ShellProvider.Configuration
    /// What a hand-off execs when it names no binary: the path this process was started from,
    /// which after an update holds the new build. Nil reads it from the process.
    public var executablePath: String?
    /// `ServerInfo.instanceID`: new for each start, the previous image's after a hand-off
    /// (`BelfryHost.handedOffInstanceID`).
    public var instanceID: String
    /// How long ended terminals' records are kept, and what time it is (tests).
    public var recordsKeepEnded: TimeInterval
    public var recordsClock: @Sendable () -> Date
    /// Set only by `TestServer` (issue 0238): what its hand-off carries besides a host's. Its key
    /// goes into the state only when `api.keyStore` is an `InMemoryDeviceKeyStore` too.
    var testServer: TestServerSettings?
    /// Set only by `TestServer`: where `prompts/1` reads the detector's events instead of running it.
    var promptEvents: String?

    public init(variant: BelfryVariant, serverName: String, data: URL, socketPath: String? = nil, webPort: UInt16,
                tailnetPort: UInt16? = nil, relyingParty: WebAuthnRelyingParty, owner: String?, api: API?,
                limits: TerminalLimits = TerminalLimits(), shell: ShellProvider.Configuration = .currentUser(),
                instanceID: String = ServerInfo.makeInstanceID(),
                recordsKeepEnded: TimeInterval = TerminalRecordStore.defaultKeepEnded,
                recordsClock: @escaping @Sendable () -> Date = { Date() }, instance: String? = nil,
                registry: BelfryInstanceRegistry? = nil, servesWeb: Bool = true) {
        self.servesWeb = servesWeb
        self.instance = instance ?? variant.defaultInstance
        self.registry = registry
        self.instanceID = instanceID
        self.recordsKeepEnded = recordsKeepEnded
        self.recordsClock = recordsClock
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

    /// The `BelfryVariant` label the wire carries for `instance`.
    public var variantLabel: BelfryVariant { BelfryInstance.variantLabel(instance) }

    /// How this server's CLI is run: `belfry-beta`, or `belfry --instance alpha`.
    public var cliCommand: String {
        instance == variant.defaultInstance ? variant.cliExecutableName : "\(variant.cliExecutableName) --instance \(instance)"
    }

    /// The command that prints where devices reach this server.
    public var urlsCommand: String { "\(variant.cliExecutableName) urls --instance \(instance)" }
}

/// belfry-host's servers over one `ShellProvider`: the browser UI (loopback), the local tier
/// (Unix socket) and the paired-device API (mutual TLS), sharing one `TerminalLimiter`, plus the
/// Bonjour advertisement and the pairing window. Everything the executable does except parsing
/// flags and printing.
public final class BelfryHost: Sendable {
    public enum Event: Sendable {
        case ready(Ready)
        #if canImport(dnssd)
        case advertised(BelfryAdvertiser.Registration)
        #endif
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
    /// Client requests (issue 0168), shared by the three servers: requests come in on the local
    /// tier, and the terminal's controller may be on any of them.
    public let clientRequests: ClientRequests
    public let authenticator: WebAuthenticator
    /// Nil when the browser UI is off (`HostConfiguration.servesWeb`).
    public let web: BelfryWebServer?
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
    public let records: TerminalRecordStore
    /// Nil off macOS, which guards nothing.
    let known: KnownAccess?
    /// The document store (issue 0182) in `<data>/documents`, served on both tiers.
    public let documents: DocumentStore
    /// Running Projects (issue 0186) in `<data>/project-runs.json`, served on both tiers.
    public let runs: RunStore
    public let startedAt = Date()
    /// What a hand-off execs when the request names no binary.
    public let executablePath: String
    /// The non-PTY runner the data services spawn through; stopped (every child killed and
    /// reaped) before a hand-off's exec, after the services' own `stop()`.
    public let commandRunner: ProcessCommandRunner

    private let logger: Logger
    private let reporter: StatusReporter
    private let handoff = Mutex<HandoffPhase>(.idle)
    /// Exec hand-offs this pid has been through, carried from image to image.
    let handoffs = HandoffCounter()
    /// Fired by an accepted hand-off; a new one for each `run`.
    private let handoffRequested = Mutex(StopSignal())
    /// The hand-off keeper this image releases once it serves (issue 0237): the one the previous
    /// image forked, or the one whose terminals this host took back after a host died.
    private let heldKeeper = Mutex<HandoffKeeper?>(nil)

    private enum HandoffPhase {
        case idle
        case checking
        /// Checked; `state` is set once the provider has stopped and the streams have ended.
        /// `keeper`: the candidate releases a hand-off keeper (issue 0237).
        case accepted(executable: String, state: HostHandoffState?, keeper: Bool)
    }

    /// Puts the CLI at `cliPath` (the variant's, beside belfry-host) first on the shells' `PATH`,
    /// and in `BROWSER` (issue 0168): tools that honor it run `$BROWSER <url>`, and `belfry <url>`
    /// is `belfry open <url>`, which asks the client in control of the terminal to open the link
    /// and exits non-zero when it can't, so list-aware tools fall back. Only shells the host
    /// spawns and local-tier creates get this base environment (issue 0207); a create's own
    /// values are layered on top, so a `BROWSER` or `PATH` it sets wins.
    public static func addCLI(at cliPath: String, to environment: inout [String: String]) {
        let folder = (cliPath as NSString).deletingLastPathComponent
        environment["PATH"] = folder + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment[browserVariable] = browserValue(cliPath)
    }

    public static let browserVariable = "BROWSER"

    /// `path` as a `BROWSER` value: as is when it has only characters no shell or `shlex` splits
    /// on, else single-quoted, which `xdg-open`, Python's `webbrowser` and `gh` all unquote.
    static func browserValue(_ path: String) -> String {
        let plain = path.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "/._+-@%,".unicodeScalars.contains($0)
        }
        return plain ? path : "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The data services belfry-host serves on `/v1/connect`, which `ServerInfo.capabilities`
    /// and `hello` advertise. `terminals` lets `processes/1` follow a terminal's foreground process, and is what `terminals/1` lists;
    /// `home` is what `files/1` expands `~` to. `logs/1` is served only when `readsSystemLog`
    /// (the user is an admin, so `log stream` works). `documents/1` is served when `documents` is
    /// given, `prompts/1` when `promptWatch` is.
    public static func dataServices(terminals: (any PTYProvider)? = nil, home: String = NSHomeDirectory(),
                                    commandRunner: any CommandRunner = ProcessCommandRunner(),
                                    readsSystemLog: Bool = userReadsSystemLog(), documents: DocumentStore? = nil,
                                    promptWatch: PromptWatch? = nil, known: KnownAccess? = nil) -> [any DataService] {
        #if canImport(Darwin)
        var services: [any DataService] = [
            HostDataService(reader: DarwinHostReader()), ProcessesDataService(reader: DarwinProcessReader(), terminals: terminals),
            FilesDataService(reader: LocalFileReader(home: home), known: known),
            GitDataService(runner: commandRunner, home: home, known: known),
            VolumesDataService(reader: DarwinVolumeReader()),
        ]
        if let promptWatch, let terminals { services.append(PromptsDataService(watch: promptWatch, terminals: terminals)) }
        if readsSystemLog { services.append(LogsDataService(runner: commandRunner)) }
        #else
        var services: [any DataService] = [
            FilesDataService(reader: LocalFileReader(home: home)), VolumesDataService(reader: LinuxVolumeReader()),
        ]
        #endif
        if let documents { services.append(DocumentsDataService(store: documents)) }
        if let terminals, let service = TerminalsDataService(provider: terminals) { services.append(service) }
        return services
    }

    /// Whether this process's user may run `log stream`: root, or a member of `admin`.
    public static func userReadsSystemLog() -> Bool {
        #if canImport(Darwin)
        let uid = getuid()
        if uid == 0 { return true }
        guard let account = getpwuid(uid), let name = account.pointee.pw_name, let admin = getgrnam("admin") else { return false }
        let adminID = Int32(bitPattern: admin.pointee.gr_gid)
        var capacity: Int32 = 64
        while capacity <= 4_096 {
            var groups = [Int32](repeating: 0, count: Int(capacity))
            var count = capacity
            if getgrouplist(name, Int32(bitPattern: account.pointee.pw_gid), &groups, &count) >= 0 {
                return groups.prefix(Int(count)).contains(adminID)
            }
            capacity *= 4
        }
        return false
        #else
        return false
        #endif
    }

    /// Grants paired devices the default-on permissions added since they paired (once each). A
    /// store that can't be written is logged and tried again at the next start.
    static func applyDefaultPermissions(_ devices: any PairedDeviceStore, logger: Logger) {
        do {
            for device in try devices.applyDefaultPermissions() {
                logger.notice("\(LogText.permissionsChanged(device.name, pinHex: device.pin.hex, to: device.permissions.names), privacy: .public) (new default)")
            }
        } catch {
            logger.error("Can't grant default permissions to paired devices: \(String(describing: error), privacy: .public)")
        }
    }

    public init(configuration: HostConfiguration) throws {
        self.configuration = configuration
        let commandRunner = ProcessCommandRunner()
        self.commandRunner = commandRunner
        let logger = BelfryLogging.logger("Host")
        self.logger = logger
        let data = configuration.data
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try BelfryLocalServer.prepareFolder((configuration.socketPath as NSString).deletingLastPathComponent)

        authenticator = try WebAuthenticator(configuration: .init(
            ownerLogin: configuration.owner, relyingParty: configuration.relyingParty, serverName: configuration.serverName,
            credentialsFile: data.appendingPathComponent("passkeys.json"), variant: configuration.variantLabel,
            cli: configuration.cliCommand))
        let authenticator = self.authenticator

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
        shell.environment[BelfryEnvironment.host] = configuration.serverName
        shell.environment[BelfryInstanceRegistry.instanceEnvironment] = configuration.instance
        let records = try Self.loadRecords(configuration, logger: logger)
        let documents = try DocumentStore(folder: data.appendingPathComponent("documents"), checks: DocumentStore.standardChecks)
        self.documents = documents
        self.records = records
        shell.records = records
        let settings = HostLimitSettings.current(data: data, logger: logger)
        shell.scrollbackLimit = settings.outputKept(shell.scrollbackLimit, logger: logger)
        provider = ShellProvider(configuration: shell)
        shell.onChange?([])

        #if canImport(Darwin)
        let accessHome = shell.homeDirectory
        let known: KnownAccess? = KnownAccess(fullDiskAccess: { KnownAccess.hasFullDiskAccess(home: accessHome) })
        let promptWatch: PromptWatch? = PromptWatch(
            source: configuration.promptEvents.map { PromptEventFile(path: $0) } ?? PromptwatchCommand(runner: commandRunner),
            terminals: provider,
            enabled: configuration.promptEvents != nil || PromptAlertSettings.isEnabled(in: data, logger: logger))
        #else
        let promptWatch: PromptWatch? = nil
        let known: KnownAccess? = nil
        #endif
        self.known = known

        let limits = settings.applied(to: configuration.limits, logger: logger)
        let limitsURL = HostLimitSettings.url(in: data)
        let limiter = TerminalLimiter(limits: limits)
        self.limiter = limiter
        let runs = try RunStore(url: data.appendingPathComponent(RunStore.fileName), provider: provider, limiter: limiter,
                                documents: documents)
        self.runs = runs
        let clientRequests = ClientRequests()
        self.clientRequests = clientRequests
        web = configuration.servesWeb
            ? try BelfryWebServer(configuration: .init(host: "127.0.0.1", port: configuration.webPort, limits: limits),
                                  provider: provider, authenticator: authenticator, limiter: limiter,
                                  clientRequests: clientRequests)
            : nil

        let platform = ServerPlatform.current()
        if let options = configuration.api {
            let store = options.keyStore ?? FileDeviceKeyStore(url: data.appendingPathComponent("device.key"),
                                                               protection: options.keyProtection)
            let key = try store.loadOrCreate()
            let identity = try DeviceIdentity(key: key, name: configuration.serverName)
            let devices = try FilePairedDeviceStore(url: data.appendingPathComponent("paired-devices.json"))
            Self.applyDefaultPermissions(devices, logger: logger)
            let account = try options.oidc.map {
                AccountBinding(configuration: $0, store: try FileAccountStore(url: data.appendingPathComponent("account.json")))
            }
            let info = ServerInfo(name: configuration.serverName, serverVersion: "belfry-host", keyHash: identity.pin.hex,
                                  platform: platform, capabilities: [], instanceID: configuration.instanceID,
                                  instance: configuration.instance)
            let pairing = PairingCoordinator(serverName: configuration.serverName, serverPin: identity.pin, devices: devices,
                                             limits: options.pairingLimits, serverPublicKey: identity.publicKeyBytes,
                                             presetPIN: options.presetPIN, presetPINs: options.presetPINs,
                                             newDevicePermissions: options.pairedDevicePermissions ?? .standard)
            api = BelfryServer(configuration: try .init(host: options.host, port: options.port, identity: identity, info: info,
                                                        limits: limits),
                               provider: provider, devices: devices, pairing: pairing, account: account, limiter: limiter,
                               dataHub: DataHub(services: Self.dataServices(terminals: provider, home: shell.homeDirectory,
                                                                            commandRunner: commandRunner, documents: documents,
                                                                            promptWatch: promptWatch, known: known)),
                               clientRequests: clientRequests, runs: runs)
            self.identity = identity
            self.keyProtection = key.protection
            self.devices = devices
        } else {
            api = nil
            identity = nil
            keyProtection = nil
            devices = nil
        }

        let relay = HandoffRelay()
        let report = StatusReporter(configuration: configuration, startedAt: startedAt, provider: provider, limiter: limiter,
                                    api: api, identity: identity, keyProtection: keyProtection, handoffs: handoffs)
        reporter = report
        local = BelfryLocalServer(
            configuration: .init(socketPath: configuration.socketPath,
                                 info: ServerInfo(name: configuration.serverName, serverVersion: "belfry-host",
                                                  keyHash: identity?.pin.hex ?? "", platform: platform, capabilities: [],
                                                  instanceID: configuration.instanceID, instance: configuration.instance),
                                 limits: limits, status: { await report.report() },
                                 handoff: { try await relay.request($0) },
                                 webSetupCode: { renew in
                                     renew ? await authenticator.renewSetupCode() : await authenticator.setupCodeStatus()
                                 },
                                 saveLimits: { try HostLimitSettings.save($0, to: limitsURL) },
                                 promptWatch: promptWatch, savePromptAlerts: { try PromptAlertSettings.save($0, in: data) }),
            provider: provider, limiter: limiter, api: api, clientRequests: clientRequests, documents: documents, runs: runs)
        executablePath = configuration.executablePath ?? Self.ownExecutablePath()
        relay.host.withLock { $0.host = self }
    }

    /// The terminal records in the data folder (issue 0097). A file that can't be read or decoded
    /// is moved aside (`terminal-records.unreadable-<time>.json`) and logged, and the host starts
    /// with no records: terminals from before then read as `unknown`, not `lost`, but none of
    /// them are lost and the old file is kept. When it can't even be moved aside, the host
    /// refuses to start rather than overwrite it.
    static func loadRecords(_ configuration: HostConfiguration, logger: Logger) throws -> TerminalRecordStore {
        let url = configuration.data.appendingPathComponent(TerminalRecordStore.fileName)
        func load() throws(TerminalRecordStore.Error) -> TerminalRecordStore {
            try TerminalRecordStore(url: url, keepEnded: configuration.recordsKeepEnded, now: configuration.recordsClock)
        }
        do {
            return try load()
        } catch .unreadable(let why) {
            let name = try TerminalRecordStore.setAside(url)
            logger.error("terminal records unreadable (\(why, privacy: .private)); moved aside to \(name, privacy: .private), starting with none")
            return try load()
        }
    }

    /// The `instanceID` of the image that handed off to this one (or of the host whose keeper
    /// this one took the terminals from, `hostPID`), when its state reads.
    public static func handedOffInstanceID(_ result: Handoff.ReadResult?, hostPID: Int32 = getpid()) -> String? {
        guard case .state(let payload, _) = result,
              let state = try? PropertyListDecoder().decode(HostHandoffState.self, from: payload),
              state.hostPID == hostPID else { return nil }
        return state.instanceID
    }

    /// Keeps `keeper` until `releaseKeeper()`.
    public func holdKeeper(_ keeper: HandoffKeeper) {
        heldKeeper.withLock { $0 = keeper }
    }

    /// Lets the held keeper go, once every terminal is served (or before this image execs another),
    /// and waits until it holds nothing. Returns its pid and the release's errno; nil when none is held.
    @discardableResult
    public func releaseKeeper() -> (pid: Int32, error: Int32)? {
        guard let keeper = heldKeeper.withLock({ held -> HandoffKeeper? in
            defer { held = nil }
            return held
        }) else { return nil }
        let error = keeper.release()
        if error == 0 {
            logger.notice("hand-off keeper \(keeper.pid, privacy: .public) released")
        } else {
            logger.error("hand-off keeper \(keeper.pid, privacy: .public) release: \(String(cString: strerror(error)), privacy: .public)")
        }
        return (keeper.pid, error)
    }

    // MARK: - Hand-off

    /// Checks `request`'s binary (`--handoff-check`), then has `run` end every stream with
    /// "server restarting", stop the provider reading its PTYs and stop the servers; the caller
    /// then calls `execHandoff(arguments:)`. Throws 409s: one already under way, or a binary that
    /// can't adopt this host's state (this host keeps running as it was).
    public func requestHandoff(_ request: LocalHandoffRequest) async throws -> LocalHandoffResponse {
        let executable = request.executable ?? executablePath
        let claimed = handoff.withLock { phase -> Bool in
            guard case .idle = phase else { return false }
            phase = .checking
            return true
        }
        guard claimed else { throw PTYProviderError.conflict("a hand-off is already under way") }
        let variant = configuration.variant.rawValue
        let check = await Task.detached { () -> Result<Set<String>, Handoff.Failure> in
            Result { () throws(Handoff.Failure) in try Handoff.checkCandidate(executable, variant: variant) }
        }.value
        let features: Set<String>
        switch check {
        case .failure(let failure):
            handoff.withLock { $0 = .idle }
            logger.error("hand-off to \(executable, privacy: .public) refused: \(failure.description, privacy: .public)")
            throw PTYProviderError.conflict(failure.description)
        case .success(let listed):
            features = listed
        }
        let nonChildren = await provider.runningNonChildren()
        if nonChildren > 0, !features.contains(Handoff.adoptsNonChildrenFeature) {
            handoff.withLock { $0 = .idle }
            let why = "\(executable) can't adopt the \(nonChildren) terminals this host took back from a hand-off keeper "
                + "(a build before 0.4.1): it would end them; hand off to this build or a later one"
            logger.error("hand-off refused: \(why, privacy: .public)")
            throw PTYProviderError.conflict(why)
        }
        let keeper = features.contains(Handoff.keeperFeature)
        if !keeper {
            logger.notice("\(executable, privacy: .public) can't release a hand-off keeper (a build before 0.4.1): handing off without one")
        }
        handoff.withLock { $0 = .accepted(executable: executable, state: nil, keeper: keeper) }
        let running = await provider.terminals().count { $0.state == .running }
        logger.notice("hand-off to \(executable, privacy: .public) accepted with \(running, privacy: .public) running terminals")
        handoffRequested.withLock { $0 }.fire()
        return LocalHandoffResponse(pid: getpid(), executable: executable, running: running, startedAt: startedAt,
                                    handoffs: handoffs.count.withLock { $0 })
    }

    /// The binary an accepted hand-off will exec, once `run` has returned for it.
    public var pendingHandoff: String? {
        handoff.withLock { phase in
            if case .accepted(let executable, .some, _) = phase { executable } else { nil }
        }
    }

    /// How long a hand-off waits for the servers to send every attached stream its restart reason.
    static let endedStreamsLimit = Duration.seconds(5)

    private func prepareHandoff() async {
        // Data connections end 1013 and every data-service child is reaped before the exec.
        await api?.dataHub.handOff()
        await commandRunner.stop()
        let shell = await provider.prepareHandoff()
        let unsent = await provider.waitForEndedStreams(upTo: Self.endedStreamsLimit)
        if unsent > 0 {
            logger.error("\(unsent, privacy: .public) terminal streams were still sending at the hand-off; they may end without the restart reason")
        }
        let sessions = await authenticator.exportSessions()
        let answers = CreateAnswersHandoff(exportedAt: Self.monotonicSeconds(), api: await api?.createOnce.export(),
                                           local: await local.tier.createOnce.export())
        let state = HostHandoffState(variant: configuration.variant.rawValue, hostPID: getpid(), writtenAt: Date(),
                                     handoffs: handoffs.count.withLock { $0 } + 1, shell: shell, webSessions: sessions,
                                     webSetupCode: await authenticator.exportSetupCode(), instanceID: configuration.instanceID,
                                     instance: configuration.instance, createAnswers: answers,
                                     runStarts: RunStartsHandoff(exportedAt: Self.monotonicSeconds(), starts: await runs.exportStarts(),
                                                                 restarts: await runs.exportRestarts()),
                                     takeBacks: handoffs.takeBacks.withLock { $0 },
                                     knownAccess: ProgramSigner.of(getpid()) == .belfry ? known?.export() : nil, testServer: await testServerHandoff())
        handoff.withLock { phase in
            if case .accepted(let executable, _, let keeper) = phase { phase = .accepted(executable: executable, state: state, keeper: keeper) }
        }
    }

    /// A test server's own part of the state (issue 0238). Nil for every other host: only a test
    /// server's configuration asks for it, and only an `InMemoryDeviceKeyStore` has a key to give.
    func testServerHandoff() async -> TestServerHandoff? {
        guard let settings = configuration.testServer, let store = configuration.api?.keyStore as? InMemoryDeviceKeyStore,
              let port = reporter.listening.withLock({ $0?.apiPort }) else { return nil }
        return TestServerHandoff(key: store.handoffKey, home: configuration.data.path, instance: configuration.instance, apiPort: port,
                                 pairingCodes: settings.pairingCodes, pairingExpiresAt: await pairing?.windowExpiresAt,
                                 permissions: settings.permissions.rawValue, restarts: settings.restarts,
                                 keepsHome: settings.keepsHome)
    }

    /// After `run` returned for an accepted hand-off: writes the state to an unlinked file, keeps
    /// it and the PTY masters across exec, and execs the binary with `arguments` (this process's,
    /// without argv[0]) plus `--adopt-fd`. When the candidate releases keepers, a hand-off keeper
    /// holds the same fds meanwhile (issue 0237) and the binary also gets `--handoff-keeper`.
    /// Returns only when that fails, after undoing it all, so the caller can run again.
    public func execHandoff(arguments: [String]) async -> String {
        let accepted = handoff.withLock { phase -> (String, HostHandoffState, Bool)? in
            if case .accepted(let executable, .some(let state), let keeper) = phase { (executable, state, keeper) } else { nil }
        }
        guard let (executable, state, usesKeeper) = accepted else { return "no hand-off was accepted" }
        // A keeper still held (a hand-off right after this image started) never outlives its exec.
        releaseKeeper()
        let failure: String
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let payload = try encoder.encode(state)
            let orphans = state.shell.orphans
            let fd = try Handoff.writeState(payload, orphans: orphans, in: configuration.data)
            let keeper = usesKeeper ? spawnKeeper(state: fd, masters: orphans.map(\.masterFD)) : nil
            let keep = Set(orphans.map(\.masterFD) + [fd] + (keeper.map { [$0.channel] } ?? []))
            Handoff.prepareDescriptors(keeping: keep)
            logger.notice("handing off to \(executable, privacy: .public): \(orphans.count, privacy: .public) running terminals")
            let code = Handoff.exec(executable, arguments: HostOptions.withoutAdoption(arguments) + [Handoff.adoptFlag, String(fd)]
                                    + (keeper.map { [Handoff.keeperFlag, $0.argument] } ?? []))
            Handoff.restoreCloseOnExec(keep)
            let released = keeper.map { keeper in
                let error = keeper.release()
                return "; hand-off keeper \(keeper.pid) " + (error == 0 ? "released" : "release: \(String(cString: strerror(error)))")
            } ?? ""
            close(fd)
            failure = "exec \(executable) failed: \(String(cString: strerror(code)))" + released
        } catch {
            failure = "can't write the hand-off state: \(error)"
        }
        logger.error("hand-off failed: \(failure, privacy: .public); serving on")
        await provider.cancelHandoff()
        await api?.dataHub.cancelHandOff()
        handoff.withLock { $0 = .idle }
        return failure
    }

    /// Forks the hand-off keeper; nil (logged) when it can't, and the hand-off goes on without.
    private func spawnKeeper(state: Int32, masters: [Int32]) -> HandoffKeeper? {
        guard let folder = HandoffKeeper.folder(data: configuration.data) else {
            logger.error("no hand-off keeper: \(self.configuration.data.path, privacy: .public)/run isn't a private folder of this user's; handing off without one")
            return nil
        }
        let started = Self.monotonicSeconds()
        do {
            let keeper = try HandoffKeeper.spawn(state: state, masters: masters, in: folder)
            let elapsed = Int((Self.monotonicSeconds() - started) * 1000)
            logger.notice("hand-off keeper \(keeper.pid, privacy: .public) holds \(masters.count, privacy: .public) terminals (started in \(elapsed, privacy: .public) ms)")
            return keeper
        } catch {
            logger.error("no hand-off keeper: \(error.description, privacy: .public); handing off without one")
            return nil
        }
    }

    /// Serves the terminals (and browser sessions) of the image that exec'd this one, or, with
    /// `recovered`, those a dead host's hand-off keeper gave back (issue 0237): then the state's
    /// master numbers are the dead host's, mapped to the fds received, its shells aren't this
    /// process's children, and input it carried is dropped (the image that died may have written
    /// it already, and typing a command twice is worse than losing it).
    public func adopt(_ result: Handoff.ReadResult, recovered: HandoffKeeper.Taken? = nil) async -> ShellProvider.HandoffAdoption {
        let adoption = await adoptTerminals(result, recovered: recovered)
        if recovered != nil { handoffs.takeBacks.withLock { $0 += 1 } }
        handoffs.last.withLock {
            $0 = HandoffOutcome(outcome: recovered == nil ? HandoffOutcome.handedOff : HandoffOutcome.takenBack, at: Date(),
                                running: adoption.running.count, ended: adoption.ended.count, failed: adoption.failed.count)
        }
        return adoption
    }

    private func adoptTerminals(_ result: Handoff.ReadResult, recovered: HandoffKeeper.Taken?) async -> ShellProvider.HandoffAdoption {
        let hostPID = recovered?.hostPID ?? getpid()
        let children = recovered == nil
        func mapped(_ orphans: [HandoffOrphan]) -> [HandoffOrphan] {
            guard let recovered else { return orphans.filter { $0.masterFD > 2 } }
            return orphans.compactMap { orphan in recovered.masters[orphan.masterFD].map { HandoffOrphan(pid: orphan.pid, masterFD: $0) } }
        }
        func adoptOrphans(_ orphans: [HandoffOrphan]) async -> ShellProvider.HandoffAdoption {
            let adopting = mapped(orphans)
            recovered?.closeMasters(except: Set(adopting.map(\.masterFD)))
            return await provider.adoptOrphans(adopting, children: children)
        }
        switch result {
        case .state(let payload, let orphans):
            do {
                var state = try PropertyListDecoder().decode(HostHandoffState.self, from: payload)
                guard state.hostPID == hostPID else { throw HostHandoffError.otherProcess(state.hostPID) }
                guard state.variant == configuration.variant.rawValue else { throw HostHandoffError.otherVariant(state.variant) }
                if let instance = state.instance, instance != configuration.instance {
                    throw HostHandoffError.otherInstance(instance)
                }
                // A test server's state holds its key; no other host ever reads one.
                if state.testServer != nil, configuration.testServer == nil { throw HostHandoffError.testServerState }
                handoffs.takeBacks.withLock { $0 = state.takeBacks ?? 0 }
                if let places = state.knownAccess, ProgramSigner.of(getpid()) == .belfry { known?.restore(places) }
                await authenticator.importSessions(state.webSessions)
                if let setup = state.webSetupCode { await authenticator.importSetupCode(setup) }
                if let answers = state.createAnswers { await restore(answers) }
                if let starts = state.runStarts { await restore(starts) }
                if let recovered {
                    var dropped = 0
                    for index in state.shell.terminals.indices {
                        if let fd = state.shell.terminals[index].masterFD { state.shell.terminals[index].masterFD = recovered.masters[fd] }
                        let terminal = state.shell.terminals[index]
                        if terminal.unwrittenInput != nil || terminal.typedInput != nil { dropped += 1 }
                        state.shell.terminals[index].unwrittenInput = nil
                        state.shell.terminals[index].unwrittenMarks = nil
                        state.shell.terminals[index].typedInput = nil
                    }
                    if dropped > 0 {
                        logger.notice("\(dropped, privacy: .public) terminals had input in flight at the failed hand-off; it is dropped, never typed twice")
                    }
                    recovered.closeMasters(except: Set(state.shell.terminals.compactMap(\.masterFD)))
                } else {
                    handoffs.count.withLock { $0 = state.handoffs }
                }
                return await provider.adopt(state.shell, children: children)
            } catch {
                if children { handoffs.count.withLock { $0 = max($0, 1) } }
                logger.error("can't read the hand-off state: \(String(describing: error), privacy: .public); adopting its terminals without it")
                return await adoptOrphans(orphans)
            }
        case .orphansOnly(let orphans, let why):
            if children { handoffs.count.withLock { $0 = max($0, 1) } }
            logger.error("can't read the hand-off state: \(why, privacy: .public); adopting its terminals without it")
            return await adoptOrphans(orphans)
        case .unreadable(let why):
            recovered?.closeMasters(except: [])
            logger.error("can't read the hand-off file: \(why, privacy: .public); no terminals adopted")
            return ShellProvider.HandoffAdoption(failed: [why])
        }
    }

    /// Remembers the creates the previous image answered (issue 0229), for what is left of each
    /// one's window. Logs only how many: the answers hold terminal secrets.
    private func restore(_ answers: CreateAnswersHandoff) async {
        let elapsed = Self.monotonicSeconds() - answers.exportedAt
        let api = await self.api?.createOnce.restore(answers.api ?? [], elapsed: elapsed) ?? 0
        let local = await self.local.tier.createOnce.restore(answers.local ?? [], elapsed: elapsed)
        if api + local > 0 {
            logger.notice("hand-off kept \(api + local, privacy: .public) remembered create answers")
        }
    }

    /// Remembers the run starts the previous image answered (issue 0239). The new image already
    /// read them from the starts file; these are measured by the monotonic clock instead.
    private func restore(_ starts: RunStartsHandoff) async {
        let restored = await runs.restoreStarts(starts.starts + (starts.restarts ?? []),
                                                elapsed: Self.monotonicSeconds() - starts.exportedAt)
        if restored > 0 {
            logger.notice("hand-off kept \(restored, privacy: .public) remembered run starts")
        }
    }

    /// Seconds on the system's monotonic clock. It counts from boot, not from this process, so it
    /// reads the same across exec: a hand-off measures the time it took with it, whatever the wall
    /// clock does meanwhile (the next image is the same process on the same boot).
    static func monotonicSeconds() -> TimeInterval {
        var now = timespec()
        clock_gettime(CLOCK_MONOTONIC, &now)
        return TimeInterval(now.tv_sec) + TimeInterval(now.tv_nsec) / 1e9
    }

    /// The path this process was started from, as given to exec: after an update replaces that
    /// file, it holds the new build. macOS asks dyld; Linux resolves argv[0] (systemd's
    /// `ExecStart` path) the same way, since `/proc/self/exe` names the replaced, deleted file.
    static func ownExecutablePath() -> String {
        #if !canImport(Darwin)
        let environment = ProcessInfo.processInfo.environment
        if let path = launchPath(argv0: CommandLine.arguments.first ?? "",
                                 currentDirectory: FileManager.default.currentDirectoryPath,
                                 searchPath: environment["PATH"],
                                 isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return path
        }
        if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
            return withoutDeletedSuffix(path)
        }
        return CommandLine.arguments[0]
        #else
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return CommandLine.arguments[0] }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard !path.hasPrefix("/") else { return (path as NSString).standardizingPath }
        return (FileManager.default.currentDirectoryPath + "/" + path as NSString).standardizingPath
        #endif
    }

    /// `argv0` as an absolute, standardized path (symlinks kept, as exec saw it): as is when
    /// absolute, against `currentDirectory` when it has a slash, else the first executable match
    /// in `searchPath`, as a shell finds it. Nil when it names nothing.
    static func launchPath(argv0: String, currentDirectory: String, searchPath: String?,
                           isExecutable: (String) -> Bool) -> String? {
        guard !argv0.isEmpty else { return nil }
        if argv0.hasPrefix("/") { return (argv0 as NSString).standardizingPath }
        if argv0.contains("/") { return (currentDirectory + "/" + argv0 as NSString).standardizingPath }
        for folder in (searchPath ?? "").split(separator: ":", omittingEmptySubsequences: false) {
            let base = folder.isEmpty ? currentDirectory : String(folder)
            let candidate = ((base.hasPrefix("/") ? base : currentDirectory + "/" + base) + "/" + argv0 as NSString).standardizingPath
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    /// `/proc/self/exe` of a replaced binary reads "<path> (deleted)"; the path is where the new one is.
    static func withoutDeletedSuffix(_ path: String) -> String {
        path.hasSuffix(" (deleted)") ? String(path.dropLast(" (deleted)".count)) : path
    }

    /// `running.json` for `belfry instances` (issue 0096); a failure is logged, never fatal.
    static func writeRunning(_ configuration: HostConfiguration, ready: Ready, startedAt: Date, logger: Logger) {
        guard let registry = configuration.registry else { return }
        let running = BelfryInstanceRunning(tag: configuration.instance, pid: getpid(), startedAt: startedAt,
                                            instanceID: configuration.instanceID, webAddresses: ready.webAddresses,
                                            apiPort: ready.apiPort, socketPath: ready.socketPath,
                                            origin: configuration.relyingParty.origin, localOnly: configuration.tailnetPort == nil,
                                            dataFolder: configuration.data.path)
        do {
            try registry.writeRunning(running)
        } catch {
            logger.error("Can't write \(registry.runningURL(configuration.instance).path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// What `GET /v1/local/status` answers.
    public func statusReport() async -> BelfryStatusReport {
        await reporter.report()
    }

    /// Runs every server until `shutdown` returns or one of them fails, then stops the rest and
    /// removes `status.json`. `onEvent` gets `.ready` once all are listening.
    public func run(onEvent: @escaping @Sendable (Event) -> Void = { _ in },
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        // After any hand-off was adopted (and again after a failed exec, harmlessly): records of
        // terminals that were running but aren't now are lost.
        await provider.reconcileRecords(at: startedAt)
        let stop = StopSignal()
        let watcher = Task {
            await shutdown()
            stop.fire()
        }
        let requested = StopSignal()
        handoffRequested.withLock { $0 = requested }
        let handoffWatcher = Task {
            await requested.wait()
            guard !Task.isCancelled else { return }
            await prepareHandoff()
            stop.fire()
        }
        var pairingEvents: Task<Void, Never>?
        if let pairing {
            let events = await pairing.events()
            pairingEvents = Task {
                for await event in events { onEvent(.pairing(event)) }
            }
        }
        #if canImport(dnssd)
        let advertiser = Mutex<BelfryAdvertiser?>(nil)
        #endif
        let reporter = self.reporter
        let started = LogText.started(variant: configuration.variantLabel.rawValue, instance: configuration.instance, version: BelfryVersion.string,
                                      pinHex: identity?.pin.hex, paired: devices?.all().count)
        let logger = self.logger
        let configuration = self.configuration
        let startedAt = self.startedAt
        let ready = ReadyCollector(socketPath: configuration.socketPath, expectsAPI: api != nil, expectsWeb: web != nil) { ready in
            reporter.listening.withLock { $0 = ready }
            Self.writeRunning(configuration, ready: ready, startedAt: startedAt, logger: logger)
            logger.notice("\(started, privacy: .public); web \(ready.webAddresses.isEmpty ? "off" : ready.webAddresses.joined(separator: ", "), privacy: .public), api \(ready.apiPort.map(String.init) ?? "off", privacy: .public), socket \(ready.socketPath, privacy: .public)")
            onEvent(.ready(ready))
        }
        defer {
            watcher.cancel()
            handoffWatcher.cancel()
            pairingEvents?.cancel()
            #if canImport(dnssd)
            advertiser.withLock { $0?.stop() }
            #endif
            statusFile.remove()
            configuration.registry?.removeRunning(configuration.instance, pid: getpid())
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
            if let web = self.web {
                group.addTask {
                    do {
                        try await web.run(onListening: { ready.webListening($0) }, until: { await stop.wait() })
                    } catch {
                        stop.fire()
                        throw error
                    }
                }
            }
            if let api, let options = configuration.api {
                let name = configuration.serverName
                let variant = configuration.variantLabel
                let logger = self.logger
                group.addTask {
                    do {
                        try await api.run(onListening: { addresses in
                            let port = addresses.first.flatMap { $0.split(separator: ":").last.flatMap { UInt16($0) } } ?? 0
                            #if canImport(dnssd)
                            if options.advertise {
                                let started = BelfryAdvertiser(info: api.servedInfo, port: port, name: name,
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
                            #endif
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
    let handoffs: HandoffCounter
    let platform = ServerPlatform.current()
    let listening = Mutex<BelfryHost.Ready?>(nil)

    init(configuration: HostConfiguration, startedAt: Date, provider: ShellProvider, limiter: TerminalLimiter, api: BelfryServer?,
         identity: DeviceIdentity?, keyProtection: DeviceKeyProtection?, handoffs: HandoffCounter = HandoffCounter()) {
        self.handoffs = handoffs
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
                            waiting: await coordinator.pinRequest == nil ? 0 : 1)
        }
        let data = await api?.dataHub.connectionStatus() ?? [:]
        let devices = api?.devices.all().sorted { $0.pairedAt < $1.pairedAt }.map {
            BelfryStatusReport.Device(name: $0.name, pinPrefix: String($0.pin.hex.prefix(prefix)), permissions: $0.permissions.names,
                                      pairedAt: $0.pairedAt, lastConnectedAt: $0.lastConnectedAt, dataConnections: data[$0.pin] ?? [])
        }
        let account = api?.account.map {
            BelfryStatusReport.Account(enabled: true, issuer: $0.configuration.issuer, ownerBound: $0.owner != nil)
        } ?? BelfryStatusReport.Account(enabled: false)
        return BelfryStatusReport(
            variant: configuration.variantLabel.rawValue, name: configuration.serverName, pid: getpid(), startedAt: startedAt,
            uptimeSeconds: max(0, Int(Date().timeIntervalSince(startedAt))),
            ports: .init(web: configuration.servesWeb ? (webPort ?? configuration.webPort) : nil,
                         tailnet: configuration.servesWeb ? configuration.tailnetPort : nil,
                         api: api == nil ? nil : (ready?.apiPort ?? configuration.api?.port), socket: configuration.socketPath),
            key: identity.map { .init(pinPrefix: String($0.pin.hex.prefix(prefix)), protection: (keyProtection ?? .software).rawValue,
                                       keyHash: $0.pin.hex) },
            terminals: .init(counting: terminals),
            limits: .init(server: ServerUsage(active: terminals.count(where: { $0.state == .running }), limit: limits.activeServer),
                          activePerCreator: limits.activePerCreator, agentPerCreator: limits.agentPerCreator,
                          createsPerMinute: limits.createRate.perMinute, serverCreatesPerMinute: limits.serverCreateRate.perMinute,
                          observersPerTerminal: limits.maxObservers),
            devices: devices, pairing: pairing, account: account, handoffs: handoffs.count.withLock { $0 },
            origin: configuration.relyingParty.origin, platform: platform, instanceID: configuration.instanceID,
            instance: configuration.instance, takeBacks: handoffs.takeBacks.withLock { $0 }, lastHandoff: handoffs.last.withLock { $0 })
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
    private let expectsWeb: Bool
    private let onReady: @Sendable (BelfryHost.Ready) -> Void

    init(socketPath: String, expectsAPI: Bool, expectsWeb: Bool = true, onReady: @escaping @Sendable (BelfryHost.Ready) -> Void) {
        self.socketPath = socketPath
        self.expectsAPI = expectsAPI
        self.expectsWeb = expectsWeb
        self.onReady = onReady
    }

    func webListening(_ addresses: [String]) { update { $0.web = addresses } }
    func localListening() { update { $0.local = true } }
    func apiListening(_ port: UInt16) { update { $0.api = port } }

    private func update(_ change: (inout State) -> Void) {
        let ready = state.withLock { state -> BelfryHost.Ready? in
            change(&state)
            guard !state.reported, state.web != nil || !expectsWeb, state.local, !expectsAPI || state.api != nil else { return nil }
            state.reported = true
            return BelfryHost.Ready(webAddresses: state.web ?? [], socketPath: socketPath, apiPort: state.api)
        }
        if let ready { onReady(ready) }
    }
}

/// What one image of the host hands the next (issue 0025). Holds secrets (process secrets,
/// browser session tokens) and scrollback: it only ever travels in an unlinked file.
struct HostHandoffState: Codable, Sendable {
    var variant: String
    var hostPID: Int32
    var writtenAt: Date
    /// Counting this one.
    var handoffs: Int
    var shell: ShellProvider.HandoffState
    /// Browser session tokens and the seconds each has left.
    var webSessions: [String: Double]
    /// The web UI's setup code (issue 0035), so a hand-off keeps it; nil from images before 0035.
    var webSetupCode: WebAuthenticator.SetupCodeHandoff?
    /// `ServerInfo.instanceID`, kept by the next image (issue 0097); nil from images before it.
    var instanceID: String?
    /// The `BelfryInstance` tag (issue 0096); nil from images before it.
    var instance: String?
    /// The creates each server remembers (issue 0229); nil from images before it. An older image
    /// ignores the key, as a property list decoder does any key it doesn't know.
    var createAnswers: CreateAnswersHandoff?
    /// The run starts the run store remembers (issue 0239); nil from images before it.
    var runStarts: RunStartsHandoff?
    /// Take-backs so far in this lineage (issue 0238); nil from images before it.
    var takeBacks: Int?
    /// Where the server already has access (issue 0273); nil from images before it, and unless both
    /// images are released builds, whose access is the same.
    var knownAccess: [KnownAccess.Place]?
    /// Only a test server's (issue 0238): its throwaway key and what it needs to serve on. Every
    /// other host leaves it nil and refuses a state that has it.
    var testServer: TestServerHandoff?
}

/// What only a test server sets on its configuration (issue 0238).
struct TestServerSettings: Sendable {
    var pairingCodes: [String]
    var permissions: DevicePermissions
    /// Restarts on its home so far (issue 0255).
    var restarts = 0
    /// Whether it keeps its home when it stops (`--keep-home`).
    var keepsHome = false
}

/// A test server's part of a hand-off state (issue 0238): the in-memory key (so clients' pins
/// still accept the next image), its home, instance and port, and its pairing codes. Its
/// pairings are in the home already.
struct TestServerHandoff: Codable, Sendable {
    /// `InMemoryDeviceKeyStore.handoffKey`.
    var key: Data
    var home: String
    var instance: String
    var apiPort: UInt16
    var pairingCodes: [String]
    var pairingExpiresAt: Date?
    /// `DevicePermissions.rawValue`.
    var permissions: Int
    /// Issue 0255; nil from images before it.
    var restarts: Int?
    var keepsHome: Bool?
}

/// The remembered run starts a hand-off carries (issue 0239), as `CreateAnswersHandoff` does.
struct RunStartsHandoff: Codable, Sendable {
    var exportedAt: TimeInterval
    var starts: [RememberedRunStart]
    /// Slot restarts (issue 0251); nil from images before them, and ignored by them.
    var restarts: [RememberedRunStart]?
}

/// The remembered create answers a hand-off carries (issue 0229). `exportedAt` is
/// `BelfryHost.monotonicSeconds()` when they were exported; each answer's `age` is by then.
struct CreateAnswersHandoff: Codable, Sendable {
    var exportedAt: TimeInterval
    /// The device API's; nil when it was off.
    var api: [CreateOnce.Remembered]?
    var local: [CreateOnce.Remembered]?
}

enum HostHandoffError: Error, CustomStringConvertible {
    case otherProcess(Int32)
    case otherVariant(String)
    case otherInstance(String)
    case testServerState

    var description: String {
        switch self {
        case .otherProcess(let pid): "written by pid \(pid), not this process"
        case .otherVariant(let variant): "written by the \(variant) variant"
        case .otherInstance(let instance): "written by instance \(instance)"
        case .testServerState: "written by a test server: only a test server reads one"
        }
    }
}

final class HandoffCounter: Sendable {
    let count = Mutex(0)
    let takeBacks = Mutex(0)
    let last = Mutex<HandoffOutcome?>(nil)
}

/// Lets the local tier's hand-off route reach the host built around it.
final class HandoffRelay: Sendable {
    struct Weak {
        weak var host: BelfryHost?
    }

    let host = Mutex(Weak())

    func request(_ request: LocalHandoffRequest) async throws -> LocalHandoffResponse {
        guard let host = host.withLock({ $0.host }) else { throw PTYProviderError.conflict("this server can't hand off") }
        return try await host.requestHandoff(request)
    }
}
