// Instance.swift

import Foundation

/// A named belfry-host on one machine (issue 0096): `prod`, `beta`, `alpha` or any tag. Each has
/// its own data folder (so its own key and `KeyPin`, pairings, passkeys and terminal records),
/// socket, ports, log subsystem and service label, and is a trust domain of its own. The tag is a
/// label on the wire, never trust.
public struct BelfryInstance: Sendable, Hashable, Encodable {
    public static let prod = "prod"
    public static let beta = "beta"
    public static let maxTagLength = 32

    /// Tags with a port block of their own; any other tag gets the next free block from
    /// `firstFreeBlock`, recorded in its config.
    public static let fixedBlocks: [String: UInt16] = ["prod": 7620, "beta": 7630, "alpha": 7640, "gamma": 7650]
    public static let firstFreeBlock: UInt16 = 7660
    public static let blockStride: UInt16 = 10

    /// `[a-z0-9-]{1,32}`, not starting with `-` (it would read as a flag).
    public static func isValidTag(_ tag: String) -> Bool {
        guard (1...maxTagLength).contains(tag.utf8.count), tag.first != "-" else { return false }
        return tag.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    public struct Ports: Codable, Sendable, Hashable {
        /// The HTTPS port `tailscale serve` listens on for the browser UI.
        public var tailnet: UInt16
        /// The browser UI's loopback port.
        public var web: UInt16
        /// The paired-device API (mutual TLS), on every interface.
        public var api: UInt16

        public init(tailnet: UInt16, web: UInt16, api: UInt16) {
            self.tailnet = tailnet
            self.web = web
            self.api = api
        }

        /// tailnet, web, api: `base`, `base + 1`, `base + 2`.
        public init(block base: UInt16) {
            self.init(tailnet: base, web: base + 1, api: base + 2)
        }

        public var all: [UInt16] { [tailnet, web, api] }
    }

    public let tag: String
    public var ports: Ports
    public var dataFolder: URL
    public var socketPath: String
    public var localOnly: Bool
    /// The browser UI's origin when it isn't `https://<tailnet name>:<tailnet port>`.
    public var origin: String?
    public var createdAt: Date?
    /// `prod` and `beta`: their folders, ports and labels predate instances and are kept as they were.
    public var builtIn: Bool { Self.isBuiltIn(tag) }
    /// Whether the registry holds an `instance.json` for it (built-ins work without one).
    public var configured: Bool

    public init(tag: String, ports: Ports, dataFolder: URL, socketPath: String? = nil, localOnly: Bool = false,
                origin: String? = nil, createdAt: Date? = nil, configured: Bool = false) {
        self.tag = tag
        self.ports = ports
        self.dataFolder = dataFolder
        self.socketPath = socketPath ?? BelfryVariant.socketPath(in: dataFolder)
        self.localOnly = localOnly
        self.origin = origin
        self.createdAt = createdAt
        self.configured = configured
    }

    public static func isBuiltIn(_ tag: String) -> Bool { tag == prod || tag == beta }

    /// The `BelfryVariant` label the wire has carried since 0023: `beta` for the beta instance,
    /// `prod` for every other.
    public static func variantLabel(_ tag: String) -> BelfryVariant { tag == beta ? .beta : .prod }

    public var variant: BelfryVariant { Self.variantLabel(tag) }

    /// prod and beta keep their bundle-id subsystems; others get `co.sstools.Belfry.<tag>`.
    public static func logSubsystem(_ tag: String) -> String {
        isBuiltIn(tag) ? variantLabel(tag).logSubsystem : "co.sstools.Belfry.\(tag)"
    }

    public var logSubsystem: String { Self.logSubsystem(tag) }

    /// prod and beta keep Belfry.app's labels; others get `co.sstools.Belfry.host.<tag>`.
    public static func launchAgentLabel(_ tag: String) -> String {
        isBuiltIn(tag) ? variantLabel(tag).launchAgentLabel : "co.sstools.Belfry.host.\(tag)"
    }

    public var launchAgentLabel: String { Self.launchAgentLabel(tag) }

    /// The systemd user unit, an instance of the `belfry-host@.service` template.
    public static func systemdUnit(_ tag: String) -> String { "belfry-host@\(tag).service" }

    public var systemdUnit: String { Self.systemdUnit(tag) }

    /// What runs it at login on this platform: the LaunchAgent label on macOS, the systemd unit on Linux.
    public static func serviceLabel(_ tag: String) -> String {
        #if os(macOS)
        launchAgentLabel(tag)
        #else
        systemdUnit(tag)
        #endif
    }

    public var serviceLabel: String { Self.serviceLabel(tag) }

    /// How a CLI named `cli` (whose build defaults to `defaultTag`) reaches this instance.
    public func cliCommand(_ cli: String, defaultTag: String) -> String {
        tag == defaultTag ? cli : "\(cli) --instance \(tag)"
    }

    /// `tailscale serve` for its browser UI.
    public var tailscaleServeCommand: String {
        "tailscale serve --bg --https=\(ports.tailnet) http://127.0.0.1:\(ports.web)"
    }

    private enum CodingKeys: String, CodingKey {
        case tag, ports, dataFolder, socketPath, localOnly, origin, createdAt, builtIn, configured, logSubsystem
        case launchAgentLabel
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tag, forKey: .tag)
        try container.encode(ports, forKey: .ports)
        try container.encode(dataFolder.path, forKey: .dataFolder)
        try container.encode(socketPath, forKey: .socketPath)
        try container.encode(localOnly, forKey: .localOnly)
        try container.encodeIfPresent(origin, forKey: .origin)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encode(builtIn, forKey: .builtIn)
        try container.encode(configured, forKey: .configured)
        try container.encode(logSubsystem, forKey: .logSubsystem)
        try container.encode(launchAgentLabel, forKey: .launchAgentLabel)
    }
}

/// `instance.json`: what `belfry instance create` records. A missing `dataFolder` is the
/// instance folder's `data`; unknown keys are ignored.
public struct BelfryInstanceConfig: Codable, Sendable, Equatable {
    public var tag: String
    public var ports: BelfryInstance.Ports
    public var dataFolder: String?
    public var socketPath: String?
    public var localOnly: Bool?
    public var origin: String?
    public var createdAt: Date?

    public init(tag: String, ports: BelfryInstance.Ports, dataFolder: String? = nil, socketPath: String? = nil,
                localOnly: Bool? = nil, origin: String? = nil, createdAt: Date? = nil) {
        self.tag = tag
        self.ports = ports
        self.dataFolder = dataFolder
        self.socketPath = socketPath
        self.localOnly = localOnly
        self.origin = origin
        self.createdAt = createdAt
    }
}

/// `running.json`: what a running host writes beside its config once it listens, and removes
/// when it stops. A file whose pid is gone is stale. No secrets.
public struct BelfryInstanceRunning: Codable, Sendable, Equatable {
    public var tag: String
    public var pid: Int32
    public var startedAt: Date
    public var version: String
    /// `ServerInfo.instanceID`: this start's id.
    public var instanceID: String?
    public var webAddresses: [String]
    public var apiPort: UInt16?
    public var socketPath: String
    public var origin: String?
    public var localOnly: Bool
    public var dataFolder: String

    public init(tag: String, pid: Int32, startedAt: Date, version: String = BelfryVersion.string, instanceID: String?,
                webAddresses: [String], apiPort: UInt16?, socketPath: String, origin: String?, localOnly: Bool,
                dataFolder: String) {
        self.tag = tag
        self.pid = pid
        self.startedAt = startedAt
        self.version = version
        self.instanceID = instanceID
        self.webAddresses = webAddresses
        self.apiPort = apiPort
        self.socketPath = socketPath
        self.origin = origin
        self.localOnly = localOnly
        self.dataFolder = dataFolder
    }
}

/// The instances on this machine: `<root>/<tag>/instance.json`, `running.json` and, for tags
/// other than prod and beta, `data/`. prod and beta are always known without a config and keep
/// the folders they have always had (macOS: `~/Library/Application Support/Belfry` — or
/// `co.sstools.Belfry` once Belfry.app has migrated it — and `co.sstools.Belfry.beta`).
public struct BelfryInstanceRegistry: Sendable, Equatable {
    public enum Layout: Sendable, Equatable {
        case macOS
        case linux
    }

    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case badTag(String)
        case exists(String)
        case notFound(String)
        case builtIn(String)
        case portsInUse(String, [UInt16])
        case failed(String)

        public var description: String {
            switch self {
            case .badTag(let tag): "bad instance tag \(tag): use 1 to 32 of a-z, 0-9 and -, not starting with -"
            case .exists(let tag): "instance \(tag) already exists"
            case .notFound(let tag): "no instance \(tag)"
            case .builtIn(let tag): "\(tag) is built in: its folder and service belong to Belfry\(tag == BelfryInstance.beta ? " Beta" : "").app"
            case .portsInUse(let tag, let ports): "ports \(ports.map(String.init).joined(separator: ", ")) are \(tag)'s"
            case .failed(let why): why
            }
        }
    }

    public static let configFile = "instance.json"
    public static let runningFile = "running.json"
    public static let dataFolderName = "data"
    /// Points the registry somewhere else (tests, a second registry); else the platform's default.
    public static let rootEnvironment = "BELFRY_INSTANCES_DIR"
    /// Selects the instance a CLI talks to (else its build's own); belfry-host sets it in its shells.
    public static let instanceEnvironment = "BELFRY_INSTANCE"

    public let root: URL
    public let home: URL
    public let layout: Layout

    public init(root: URL? = nil, home: URL = URL(fileURLWithPath: NSHomeDirectory()), layout: Layout = .current,
                environment: [String: String] = [:]) {
        self.home = home
        self.layout = layout
        self.root = root ?? Self.defaultRoot(home: home, layout: layout, environment: environment)
    }

    /// The registry the environment names (`BELFRY_INSTANCES_DIR`), else this platform's default.
    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> BelfryInstanceRegistry {
        let named = environment[rootEnvironment].flatMap { $0.isEmpty ? nil : $0 }
        return BelfryInstanceRegistry(root: named.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) },
                                      environment: environment)
    }

    /// macOS: `~/Library/Application Support/co.sstools.Belfry.instances`. Linux:
    /// `$XDG_DATA_HOME/belfry/instances` (`~/.local/share/belfry/instances`).
    public static func defaultRoot(home: URL, layout: Layout, environment: [String: String]) -> URL {
        switch layout {
        case .macOS:
            return home.appendingPathComponent("Library/Application Support/co.sstools.Belfry.instances")
        case .linux:
            let data = environment["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
                ?? home.appendingPathComponent(".local/share")
            return data.appendingPathComponent("belfry/instances")
        }
    }

    public func folder(_ tag: String) -> URL { root.appendingPathComponent(tag) }
    public func configURL(_ tag: String) -> URL { folder(tag).appendingPathComponent(Self.configFile) }
    public func runningURL(_ tag: String) -> URL { folder(tag).appendingPathComponent(Self.runningFile) }
    /// Where a new instance's data goes (and, on Linux, prod's and beta's).
    public func defaultDataFolder(_ tag: String) -> URL { folder(tag).appendingPathComponent(Self.dataFolderName) }
    /// launchd's stdout and stderr for an installed instance.
    public func logURL(_ tag: String) -> URL { folder(tag).appendingPathComponent("host.log") }

    /// prod's and beta's folders as they have always been, so nothing moves and nobody re-pairs.
    public func builtInDataFolder(_ tag: String) -> URL {
        guard layout == .macOS else { return defaultDataFolder(tag) }
        let support = home.appendingPathComponent("Library/Application Support")
        if tag == BelfryInstance.beta { return support.appendingPathComponent(BelfryVariant.beta.bundleIdentifier) }
        let migrated = support.appendingPathComponent(BelfryVariant.prod.bundleIdentifier)
        if FileManager.default.fileExists(atPath: migrated.appendingPathComponent(".migrated-from-legacy").path) {
            return migrated
        }
        return support.appendingPathComponent("Belfry")
    }

    public func readConfig(_ tag: String) throws(Error) -> BelfryInstanceConfig? {
        let url = configURL(tag)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let config = try BelfryJSON.decoder().decodeUntrusted(BelfryInstanceConfig.self, from: Data(contentsOf: url))
            guard config.tag == tag else { throw Error.failed("\(url.path) is for \(config.tag), not \(tag)") }
            return config
        } catch let error as Error {
            throw error
        } catch {
            throw .failed("can't read \(url.path): \(error)")
        }
    }

    /// The instance `tag` names: its config, else prod's or beta's built-in defaults, else a
    /// fixed-block tag (alpha, gamma) with its block and the default data folder. Nil for any
    /// other tag without a config.
    public func instance(_ tag: String) throws(Error) -> BelfryInstance? {
        guard BelfryInstance.isValidTag(tag) else { throw .badTag(tag) }
        if let config = try readConfig(tag) {
            let data = config.dataFolder.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? (BelfryInstance.isBuiltIn(tag) ? builtInDataFolder(tag) : defaultDataFolder(tag))
            return BelfryInstance(tag: tag, ports: config.ports, dataFolder: data,
                                  socketPath: config.socketPath.map { ($0 as NSString).expandingTildeInPath },
                                  localOnly: config.localOnly ?? false, origin: config.origin, createdAt: config.createdAt,
                                  configured: true)
        }
        guard let base = BelfryInstance.fixedBlocks[tag] else { return nil }
        let data = BelfryInstance.isBuiltIn(tag) ? builtInDataFolder(tag) : defaultDataFolder(tag)
        return BelfryInstance(tag: tag, ports: .init(block: base), dataFolder: data)
    }

    /// Every instance worth listing: prod and beta when they have a folder or a config, every
    /// folder with a config, and alpha or gamma when one runs without a config (a `running.json`
    /// or a socket in its folder; issue 0106). prod, beta, then by tag.
    public func all() -> [BelfryInstance] {
        var tags = Set<String>()
        if let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
            for name in names where BelfryInstance.isValidTag(name)
                && FileManager.default.fileExists(atPath: configURL(name).path) {
                tags.insert(name)
            }
        }
        for tag in BelfryInstance.fixedBlocks.keys where !BelfryInstance.isBuiltIn(tag) && !tags.contains(tag) {
            let socket = BelfryVariant.socketPath(in: defaultDataFolder(tag))
            if FileManager.default.fileExists(atPath: runningURL(tag).path) || FileManager.default.fileExists(atPath: socket) {
                tags.insert(tag)
            }
        }
        for tag in [BelfryInstance.prod, BelfryInstance.beta]
        where FileManager.default.fileExists(atPath: builtInDataFolder(tag).path) {
            tags.insert(tag)
        }
        let order = [BelfryInstance.prod: 0, BelfryInstance.beta: 1]
        return tags.sorted { (order[$0] ?? 2, $0) < (order[$1] ?? 2, $1) }.compactMap { try? instance($0) }
    }

    /// `tag`'s fixed block, else the first block from 7660 that no listed instance uses.
    public func allocatePorts(for tag: String) -> BelfryInstance.Ports {
        if let base = BelfryInstance.fixedBlocks[tag] { return .init(block: base) }
        let used = Set(all().flatMap(\.ports.all))
        var base = BelfryInstance.firstFreeBlock
        while base < UInt16.max - BelfryInstance.blockStride {
            let block = BelfryInstance.Ports(block: base)
            if used.isDisjoint(with: block.all) { return block }
            base += BelfryInstance.blockStride
        }
        return .init(block: BelfryInstance.firstFreeBlock)
    }

    /// The instance `create` would make, without writing anything.
    public func plan(_ tag: String, ports overrides: PortOverrides = PortOverrides(), localOnly: Bool = false,
                     origin: String? = nil, now: Date = Date()) throws(Error) -> BelfryInstance {
        guard BelfryInstance.isValidTag(tag) else { throw .badTag(tag) }
        if BelfryInstance.isBuiltIn(tag) { throw .builtIn(tag) }
        if FileManager.default.fileExists(atPath: configURL(tag).path) { throw .exists(tag) }
        var ports = allocatePorts(for: tag)
        if let port = overrides.tailnet { ports.tailnet = port }
        if let port = overrides.web { ports.web = port }
        if let port = overrides.api { ports.api = port }
        var others = all()
        for builtIn in [BelfryInstance.prod, BelfryInstance.beta] where !others.contains(where: { $0.tag == builtIn }) {
            if let instance = try? instance(builtIn) { others.append(instance) }
        }
        for other in others where other.tag != tag {
            let clash = Set(other.ports.all).intersection(ports.all.filter { $0 != 0 })
            if !clash.isEmpty { throw .portsInUse(other.tag, clash.sorted()) }
        }
        return BelfryInstance(tag: tag, ports: ports, dataFolder: defaultDataFolder(tag), localOnly: localOnly,
                              origin: origin, createdAt: now, configured: true)
    }

    public struct PortOverrides: Sendable, Equatable {
        public var tailnet: UInt16?
        public var web: UInt16?
        public var api: UInt16?

        public init(tailnet: UInt16? = nil, web: UInt16? = nil, api: UInt16? = nil) {
            self.tailnet = tailnet
            self.web = web
            self.api = api
        }
    }

    /// Writes `instance`'s config and makes its data folder (0700). An existing data folder (one
    /// kept by `remove` without deleting data) is reused, key and pairings included.
    public func create(_ instance: BelfryInstance) throws(Error) {
        let files = FileManager.default
        guard !files.fileExists(atPath: configURL(instance.tag).path) else { throw .exists(instance.tag) }
        let config = BelfryInstanceConfig(tag: instance.tag, ports: instance.ports, localOnly: instance.localOnly,
                                          origin: instance.origin, createdAt: instance.createdAt)
        do {
            for folder in [root, folder(instance.tag), instance.dataFolder] {
                try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let encoder = BelfryJSON.encoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try Self.writePrivate(encoder.encode(config), to: configURL(instance.tag))
        } catch {
            throw .failed("can't create \(instance.tag): \(error)")
        }
    }

    /// Removes `tag`'s config and live status; with `deleteData`, its whole folder.
    public func remove(_ tag: String, deleteData: Bool) throws(Error) {
        guard BelfryInstance.isValidTag(tag) else { throw .badTag(tag) }
        if BelfryInstance.isBuiltIn(tag) { throw .builtIn(tag) }
        let files = FileManager.default
        guard files.fileExists(atPath: configURL(tag).path) else { throw .notFound(tag) }
        do {
            if deleteData {
                try files.removeItem(at: folder(tag))
            } else {
                try files.removeItem(at: configURL(tag))
                try? files.removeItem(at: runningURL(tag))
            }
        } catch {
            throw .failed("can't remove \(tag): \(error)")
        }
    }

    public func readRunning(_ tag: String) -> BelfryInstanceRunning? {
        guard let data = try? Data(contentsOf: runningURL(tag)) else { return nil }
        return try? BelfryJSON.decoder().decodeUntrusted(BelfryInstanceRunning.self, from: data)
    }

    public func writeRunning(_ running: BelfryInstanceRunning) throws {
        try FileManager.default.createDirectory(at: folder(running.tag), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Self.writePrivate(BelfryJSON.encoder().encode(running), to: runningURL(running.tag))
    }

    /// Removes the live status only when `pid` wrote it, so a stopping image can't remove the
    /// file of a host that started since.
    public func removeRunning(_ tag: String, pid: Int32) {
        guard readRunning(tag)?.pid == pid else { return }
        try? FileManager.default.removeItem(at: runningURL(tag))
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw Error.failed("can't write \(temporary.path)")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
}

extension BelfryInstanceRegistry.Layout {
    public static var current: Self {
        #if os(macOS)
        .macOS
        #else
        .linux
        #endif
    }
}

extension BelfryVariant {
    /// The instance this build's executables serve and talk to when no `--instance` names one.
    public var defaultInstance: String { rawValue }
}

/// The service definitions an installed instance runs under: a LaunchAgent on macOS, an instance
/// of the `belfry-host@.service` systemd user template on Linux. Text only; installing (and
/// running launchctl or systemctl) is BelfryShell's.
public enum BelfryServiceDefinition {
    /// `<launchAgents>/<label>.plist` for `instance`, run as `<host> --instance <tag>`.
    public static func launchAgent(_ instance: BelfryInstance, hostExecutable: String, log: URL) -> [String: Any] {
        [
            "Label": instance.launchAgentLabel,
            "ProgramArguments": [hostExecutable, "--instance", instance.tag],
            "RunAtLoad": true,
            // Restarted after a crash only: `belfry server stop` (SIGTERM, exit 0) leaves it stopped.
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
            "ProcessType": "Interactive",
            "Umask": 63,
            "StandardOutPath": log.path,
            "StandardErrorPath": log.path,
        ]
    }

    public static func launchAgentData(_ instance: BelfryInstance, hostExecutable: String, log: URL) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: launchAgent(instance, hostExecutable: hostExecutable, log: log),
                                           format: .xml, options: 0)
    }

    public static let systemdTemplateName = "belfry-host@.service"

    /// The template every instance runs from: `systemctl --user enable --now belfry-host@<tag>`.
    public static func systemdTemplate(hostExecutable: String) -> String {
        """
        [Unit]
        Description=Belfry host (instance %i)
        After=network-online.target

        [Service]
        ExecStart=\(systemdQuoted(hostExecutable)) --instance %i
        # `systemctl --user reload` is an exec hand-off: same pid, every shell kept, and the file
        # at the ExecStart path runs (the new build after an update; one that fails the check is refused).
        ExecReload=/bin/kill -USR1 $MAINPID
        Restart=on-failure
        RestartSec=10
        # Only the host is killed when it stops or crashes, not a hand-off keeper and the shells it
        # holds for the next start (issue 0237).
        KillMode=process
        UMask=0077
        # The unit's cgroup holds the host and every shell it serves.
        MemoryHigh=384M
        MemoryMax=512M
        TasksMax=512

        [Install]
        WantedBy=default.target

        """
    }

    static func systemdQuoted(_ path: String) -> String {
        guard path.contains(where: { $0 == " " || $0 == "\"" || $0 == "\\" || $0 == "%" }) else { return path }
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%")
        return "\"\(escaped)\""
    }
}
