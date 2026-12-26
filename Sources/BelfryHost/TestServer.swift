// TestServer.swift

import BelfryIdentity
import BelfryPAKE
import BelfryProtocol
import BelfryServer
import BelfryShell
import BelfryWeb
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
@preconcurrency import Glibc
#elseif canImport(Musl)
@preconcurrency import Musl
#endif
import Foundation

/// `belfry-host test-server`'s flags (issue 0215).
public struct TestServerOptions: Sendable, Equatable {
    public var json = false
    /// Nil picks `test-<8 hex digits>`.
    public var instance: String?
    /// The folder the home is made in (a new `belfry-test-XXXXXX` in it); nil is the temporary folder.
    public var tempFolder: URL?
    public var pairingWindow: Duration = TestServerOptions.defaultPairingWindow
    /// Stop when stdin reaches its end, so a test harness that dies takes the server with it.
    public var exitsWithStdin = false
    /// What the device that pairs gets; nil is `DevicePermissions.standard`.
    public var permissions: DevicePermissions?
    /// How many devices may pair, each with a code of its own (issue 0219).
    public var devices = 1
    /// `--fail-next-handoff`: the next image after a hand-off fails once, as
    /// `BelfryHostMain.testFailureVariable` names it (issue 0238).
    public var failNextHandoff: String?
    /// `--resume HOME`: takes back the terminals a failed image of the test server in `HOME` left
    /// with its hand-off keeper, and serves on with its key, pairings and port (issue 0238).
    public var resume: URL?
    /// Set only by a hand-off's exec (issue 0238), as `HostOptions.adoptFD`.
    public var adoptFD: Int32?
    /// Set only by a hand-off's exec, as `HostOptions.handoffKeeper`.
    public var handoffKeeper: HandoffKeeper?

    /// `--fail-next-handoff`'s values and the failure each one is.
    public static let handoffFailures = ["crash": "crash-in-adopt", "exit": "exit-before-serving", "hang": "hang-before-serving"]

    public static let devicesRange = 1...8
    public static let defaultPairingWindow = Duration.seconds(300)
    public static let instancePrefix = "test-"

    public init() {}

    public static func parse(_ arguments: [String]) throws(HostOptions.ParseError) -> TestServerOptions {
        var options = TestServerOptions()
        var remaining = arguments[...]
        var makesHome: [String] = []
        func value(_ flag: String) throws(HostOptions.ParseError) -> String {
            guard let value = remaining.popFirst() else { throw .missingValue(flag) }
            return value
        }
        while let argument = remaining.popFirst() {
            if ["--instance", "--temp-dir", "--pairing-seconds", "--permissions", "--devices"].contains(argument) {
                makesHome.append(argument)
            }
            switch argument {
            case "--json": options.json = true
            case "--instance": options.instance = try value(argument)
            case "--fail-next-handoff":
                let text = try value(argument)
                guard let failure = handoffFailures[text] else { throw .badValue(argument, text) }
                options.failNextHandoff = failure
            case "--resume":
                options.resume = URL(fileURLWithPath: (try value(argument) as NSString).expandingTildeInPath, isDirectory: true)
            case Handoff.adoptFlag:
                let text = try value(argument)
                guard let fd = Int32(text), fd > 2 else { throw .badValue(argument, text) }
                options.adoptFD = fd
            case Handoff.keeperFlag:
                let text = try value(argument)
                guard let keeper = HandoffKeeper.parse(text) else { throw .badValue(argument, text) }
                options.handoffKeeper = keeper
            case "--temp-dir":
                options.tempFolder = URL(fileURLWithPath: (try value(argument) as NSString).expandingTildeInPath, isDirectory: true)
            case "--pairing-seconds":
                let text = try value(argument)
                guard let seconds = Int(text), (10...86_400).contains(seconds) else { throw .badValue(argument, text) }
                options.pairingWindow = .seconds(seconds)
            case "--exit-with-stdin": options.exitsWithStdin = true
            case "--permissions": options.permissions = try parsePermissions(try value(argument))
            case "--devices":
                let text = try value(argument)
                guard let count = Int(text), devicesRange.contains(count) else { throw .badValue(argument, text) }
                options.devices = count
            case "-h", "--help": throw .help
            case "-v", "--version": throw .version
            default: throw .unknown(argument)
            }
        }
        // A hand-off's exec passes the first start's flags on; the state decides then.
        if options.resume != nil, options.adoptFD == nil, let flag = makesHome.first {
            throw .instance("\(flag) makes a new server; --resume serves the one in its home as it was")
        }
        return options
    }

    /// `controlOwn,observeLocal` as `belfry devices` prints them; `none` or nothing is no permissions.
    public static func parsePermissions(_ text: String) throws(HostOptions.ParseError) -> DevicePermissions {
        let names = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if names == ["none"] { return [] }
        var permissions: DevicePermissions = []
        for name in names {
            guard let permission = DevicePermissions.named.first(where: { $0.name == name })?.permission else {
                throw .unknownPermission(name)
            }
            permissions.formUnion(permission)
        }
        return permissions
    }

    public static func usage(_ variant: BelfryVariant) -> String {
        let host = variant.hostExecutableName
        let cli = variant.cliExecutableName
        return """
            usage: \(host) test-server [--json] [--instance test-NAME] [--temp-dir DIR] [--pairing-seconds N] [--exit-with-stdin]
                   [--permissions LIST] [--devices N] [--fail-next-handoff crash|exit|hang]
                   \(host) test-server --resume HOME [--json] [--exit-with-stdin] [--fail-next-handoff crash|exit|hang]
                   (also `\(cli) test-server ...`)

            A throwaway server for automated tests: a new temporary home, the paired-device API on a free
            127.0.0.1 port, no Bonjour, no web UI, a software key kept only in memory (never the Keychain
            or the Secure Enclave), an instance of its own, and one pairing window opened at start whose
            PINs are printed. It holds nothing of the user's, so agents may run it. When ready it prints one
            line (with --json, one JSON object: address, url, port, pin, socket, pid, instance, home,
            pairingCode, pairingCodes, pairingExpiresAt, variant, version, permissions); pairing events go
            to stderr.

            Pair a client with it, then use it:
              BELFRY_CLIENT_HOME=$(mktemp -d) \(cli) hosts pair <address> --pin <pairingCode> --key-pin <pin>

            It stops on SIGTERM, SIGINT or SIGHUP (and stdin's end with --exit-with-stdin): it ends its
            terminals and deletes its home.

            It can be handed off (`\(cli) handoff --socket <socket>`): the same pid execs the binary again
            and keeps its terminals, key, pairings, port and home, and prints its ready line again with
            handoffs one higher. With --fail-next-handoff the image after the next hand-off fails once
            (crash: killed by SIGKILL, exit: exit status 1, hang: never serves; kill it) and leaves the
            terminals with a hand-off keeper. Nothing restarts a test server: start it again with
            --resume <its home> (the ready line's home), which takes the terminals back and serves the
            same key, pairings and port; its ready line has takeBacks one higher. A home nobody resumes
            stays until the keeper gives up (10 minutes; its shells then end): delete it then.

              --json               print the ready line as JSON
              --instance test-NAME its instance name (default test-<random>); refused if it is taken
              --temp-dir DIR       where the home is made (default the temporary folder); never in a
                                   Belfry data folder
              --pairing-seconds N  how long the pairing window stays open (default \(Int(defaultPairingWindow.components.seconds)))
              --exit-with-stdin    also stop when stdin ends
              --permissions LIST   what the paired device gets, comma-separated as `\(cli) devices` prints
                                   them (\(DevicePermissions.named.map(\.name).joined(separator: ", "))), or
                                   none; default \(DevicePermissions.standard.names.joined(separator: ","))
              --devices N          how many devices may pair (\(devicesRange.lowerBound) to \(devicesRange.upperBound), default 1), each with its
                                   own code from pairingCodes, one at a time and in order
                                   (pairingCodes[0], which is pairingCode, first); all get --permissions
              --fail-next-handoff crash|exit|hang
                                   the image after the next hand-off fails once that way, after adopting
              --resume HOME        take back the terminals of the test server whose home is HOME after a
                                   failed image, and serve on as it; only with --json, --exit-with-stdin
                                   and --fail-next-handoff
            """
    }
}

public enum TestServerError: Error, Equatable, CustomStringConvertible {
    case badInstance(String)
    case instanceTaken(String)
    case protectedFolder(String, protected: String)
    case home(String)
    case resume(String)

    public var description: String {
        switch self {
        case .badInstance(let tag):
            "bad instance \(tag): a test server's is \(TestServerOptions.instancePrefix) and up to "
                + "\(BelfryInstance.maxTagLength - TestServerOptions.instancePrefix.count) of [a-z0-9-]"
        case .instanceTaken(let tag): "instance \(tag) is taken: a test server never serves an existing instance"
        case .protectedFolder(let folder, let protected):
            "\(folder) is in Belfry's data (\(protected)): a test server's home must be somewhere else"
        case .home(let why): "can't make the test server's home: \(why)"
        case .resume(let why): "can't serve on: \(why)"
        }
    }
}

/// What the test server prints when it is ready: everything a client needs to pair with it and
/// to reach it. The PIN is this throwaway server's only.
public struct TestServerReady: Codable, Sendable, Equatable {
    /// `127.0.0.1:<port>`, what `hosts pair` takes.
    public var address: String
    public var url: String
    public var port: UInt16
    /// The server's `KeyPin`, hex: a client pins it (`hosts pair --key-pin`).
    public var pin: String
    /// The local tier's socket (`BELFRY_SOCKET`).
    public var socket: String
    public var pid: Int32
    public var instance: String
    public var home: String
    /// The PIN the open pairing window accepts, once: `pairingCodes[0]`.
    public var pairingCode: String
    /// Every device's code, used in order (`--devices`). Added by 0219; nil in a line from an older
    /// server.
    public var pairingCodes: [String]?
    public var pairingExpiresAt: Date?
    public var variant: String
    public var version: String
    /// What the device that pairs gets (`DevicePermissions` names). Added by 0217; nil in a line
    /// from an older server.
    public var permissions: [String]?
    /// Hand-offs this pid has been through (issue 0238); nil from an older server.
    public var handoffs: Int?
    /// Take-backs after a failed image, carried across hand-offs and `--resume`s; nil from an older
    /// server.
    public var takeBacks: Int?
    /// What this image adopted: nil for a first start (and from an older server).
    public var lastHandoff: HandoffOutcome?
    /// `ServerCapability.testServerHandoff` and later ones; nil from an older server.
    public var capabilities: [String]?

    /// One line, keys sorted, slashes as they are.
    public func jsonLine() throws -> Data {
        let encoder = BelfryJSON.encoder()
        encoder.outputFormatting.insert(.withoutEscapingSlashes)
        return try encoder.encode(self) + Data("\n".utf8)
    }
}

/// A belfry-host for automated tests (issue 0215), in a home of its own that it deletes when it
/// stops. Everything that names the user's servers is refused: an existing instance, a home
/// inside any Belfry data folder. Its key is an `InMemoryDeviceKeyStore`'s.
public final class TestServer: Sendable {
    public enum Event: Sendable {
        case ready(TestServerReady)
        case pairing(PairingCoordinator.Event)
    }

    public let home: URL
    public let instance: String
    /// `pairingCodes[0]`.
    public let pairingCode: String
    /// One per device that may pair, in the order they pair.
    public let pairingCodes: [String]
    public let host: BelfryHost
    public let keyStore: InMemoryDeviceKeyStore
    /// What the device that pairs gets.
    public let permissions: DevicePermissions

    /// Checks `options`, makes the home and the host. The home is removed again when this throws.
    public convenience init(options: TestServerOptions, variant: BelfryVariant, registry: BelfryInstanceRegistry,
                            shell: ShellProvider.Configuration = .currentUser()) throws {
        let instance = options.instance ?? Self.randomInstance()
        try Self.checkInstance(instance, registry: registry)
        let parent = (options.tempFolder ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
        let protected = Self.protectedFolders(registry: registry)
        try Self.checkOutside(protected, Self.canonical(parent.path), mayHold: true)
        let home = try Self.makeHome(in: parent)
        do {
            try Self.checkOutside(protected, home.path)
            var codes: [String] = []
            while codes.count < options.devices {
                let code = PINPairing.makePIN()
                if !codes.contains(code) { codes.append(code) }
            }
            try self.init(home: home, instance: instance, keyStore: InMemoryDeviceKeyStore(), port: 0,
                          codes: codes, openCodes: codes, window: options.pairingWindow,
                          permissions: options.permissions ?? .standard, instanceID: ServerInfo.makeInstanceID(),
                          variant: variant, shell: shell)
        } catch {
            try? FileManager.default.removeItem(at: home)
            throw error
        }
    }

    /// The test server a hand-off's state names (issue 0238): the previous image's, after an exec
    /// (`hostPID` is this process), or a dead one's whose keeper gave the state back (`--resume`,
    /// `hostPID` its pid; `resuming` the home given). Same key, home, instance, port and pairing
    /// codes; the window opens again for the codes not used yet while it has time left.
    convenience init(continuing result: Handoff.ReadResult, hostPID: Int32, resuming: URL?, variant: BelfryVariant,
         registry: BelfryInstanceRegistry, shell: ShellProvider.Configuration = .currentUser()) throws {
        guard case .state(let payload, _) = result else { throw TestServerError.resume("the hand-off state can't be read") }
        let state = try PropertyListDecoder().decode(HostHandoffState.self, from: payload)
        guard let carried = state.testServer else { throw TestServerError.resume("the hand-off state isn't a test server's") }
        guard state.hostPID == hostPID, state.variant == variant.rawValue else {
            throw TestServerError.resume("the hand-off state is another process's or variant's")
        }
        let home = URL(fileURLWithPath: Self.canonical(carried.home), isDirectory: true)
        if let resuming, Self.canonical(resuming.path) != home.path {
            throw TestServerError.resume("the keeper in \(resuming.path) holds the terminals of \(home.path)")
        }
        try Self.checkResumable(home, registry: registry)
        guard state.instance == carried.instance else { throw TestServerError.resume("the hand-off state names two instances") }
        try Self.checkInstance(carried.instance, registry: registry)
        let paired = (try? FilePairedDeviceStore(url: home.appendingPathComponent("paired-devices.json")).all().count) ?? 0
        let open = Array(carried.pairingCodes.dropFirst(paired))
        let left = carried.pairingExpiresAt.map { $0.timeIntervalSinceNow } ?? 0
        try self.init(home: home, instance: carried.instance, keyStore: try InMemoryDeviceKeyStore(handoffKey: carried.key),
                      port: carried.apiPort, codes: carried.pairingCodes, openCodes: left >= 1 ? open : [],
                      window: .milliseconds(Int(max(left, 1) * 1000)),
                      permissions: DevicePermissions(rawValue: carried.permissions),
                      instanceID: state.instanceID ?? ServerInfo.makeInstanceID(), variant: variant, shell: shell)
    }

    private init(home: URL, instance: String, keyStore: InMemoryDeviceKeyStore, port: UInt16, codes: [String], openCodes: [String],
                 window: Duration, permissions: DevicePermissions, instanceID: String, variant: BelfryVariant,
                 shell: ShellProvider.Configuration) throws {
        let socket = BelfryVariant.socketPath(in: home)
        guard socket.utf8.count < 104 else {
            throw TestServerError.home("its socket path \(socket) is too long for a Unix socket; pass a shorter --temp-dir")
        }
        var configuration = HostConfiguration(
            variant: variant, serverName: instance, data: home, webPort: 0,
            relyingParty: WebAuthnRelyingParty(id: "localhost", origin: "http://localhost"), owner: nil,
            api: .init(host: "127.0.0.1", port: port, keyProtection: .software, advertise: false,
                       pairingLimits: .init(window: window), opensPairingAtStart: !openCodes.isEmpty,
                       keyStore: keyStore, presetPIN: openCodes.first, pairedDevicePermissions: permissions,
                       presetPINs: Array(openCodes.dropFirst())),
            shell: shell, instanceID: instanceID, instance: instance, registry: nil, servesWeb: false)
        configuration.testServer = TestServerSettings(pairingCodes: codes, permissions: permissions)
        host = try BelfryHost(configuration: configuration)
        self.home = home
        self.instance = instance
        self.keyStore = keyStore
        self.permissions = permissions
        pairingCode = codes[0]
        pairingCodes = codes
    }

    /// A home `--resume` may serve: a test server's (`belfry-test-*`, a folder of this user's only
    /// it can enter) and in none of Belfry's data folders.
    static func checkResumable(_ home: URL, registry: BelfryInstanceRegistry) throws {
        let path = canonical(home.path)
        try checkOutside(protectedFolders(registry: registry), path)
        var info = stat()
        guard (path as NSString).lastPathComponent.hasPrefix("belfry-test-"), lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw TestServerError.resume("\(path) isn't a test server's home")
        }
    }

    static func randomInstance() -> String {
        var generator = SystemRandomNumberGenerator()
        let value = UInt32.random(in: 0...UInt32.max, using: &generator)
        let hex = String(value, radix: 16)
        return TestServerOptions.instancePrefix + String(repeating: "0", count: 8 - hex.count) + hex
    }

    /// A test server's own name: `test-...`, and no instance this machine has or builds in.
    static func checkInstance(_ tag: String, registry: BelfryInstanceRegistry) throws {
        guard BelfryInstance.isValidTag(tag), tag.hasPrefix(TestServerOptions.instancePrefix),
              tag.count > TestServerOptions.instancePrefix.count else { throw TestServerError.badInstance(tag) }
        let known = (try? registry.instance(tag)) ?? nil
        if known != nil || BelfryInstance.isBuiltIn(tag) || BelfryInstance.fixedBlocks[tag] != nil
            || FileManager.default.fileExists(atPath: registry.folder(tag).path)
            || registry.all().contains(where: { $0.tag == tag }) {
            throw TestServerError.instanceTaken(tag)
        }
    }

    /// Every folder that holds a Belfry server's data on this machine: the instance registry, prod's
    /// and beta's folders (both of prod's historic ones), and every instance's data folder.
    public static func protectedFolders(registry: BelfryInstanceRegistry) -> [String] {
        var folders = [registry.root, registry.builtInDataFolder(BelfryInstance.prod),
                       registry.builtInDataFolder(BelfryInstance.beta)]
        if registry.layout == .macOS {
            let support = registry.home.appendingPathComponent("Library/Application Support")
            folders += [support.appendingPathComponent("Belfry"),
                        support.appendingPathComponent(BelfryVariant.prod.bundleIdentifier),
                        support.appendingPathComponent(BelfryVariant.beta.bundleIdentifier)]
        }
        for tag in BelfryInstance.fixedBlocks.keys {
            if let instance = (try? registry.instance(tag)) ?? nil { folders.append(instance.dataFolder) }
        }
        folders += registry.all().map(\.dataFolder)
        return Array(Set(folders.map { canonical($0.path) })).sorted()
    }

    /// Refuses `path` when it is one of `protected` or inside one, or, unless `mayHold` (the folder
    /// the home is made in, which gets only a new folder), when it holds one.
    static func checkOutside(_ protected: [String], _ path: String, mayHold: Bool = false) throws {
        for folder in protected where path == folder || path.hasPrefix(folder + "/") || (!mayHold && folder.hasPrefix(path + "/")) {
            throw TestServerError.protectedFolder(path, protected: folder)
        }
    }

    /// `path` with symlinks resolved as far as it exists (`/var` is `/private/var` on macOS), the
    /// rest appended, so a folder that isn't made yet compares the same as when it is.
    static func canonical(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        var existing = standard
        var tail: [String] = []
        while !existing.isEmpty, existing != "/" {
            if let resolved = realpath(existing, nil) {
                defer { free(resolved) }
                let base = String(cString: resolved)
                return tail.isEmpty ? base : (base as NSString).appendingPathComponent(tail.reversed().joined(separator: "/"))
            }
            tail.append((existing as NSString).lastPathComponent)
            existing = (existing as NSString).deletingLastPathComponent
        }
        return standard
    }

    static func makeHome(in parent: URL) throws -> URL {
        var template = Array(Self.canonical(parent.path).appending("/belfry-test-XXXXXX").utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }
        guard made != nil else {
            throw TestServerError.home("in \(parent.path): \(String(cString: strerror(errno)))")
        }
        let path = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: Self.canonical(path), isDirectory: true)
    }

    /// Serves until `shutdown` returns. `.ready` comes once everything listens and the pairing
    /// window is open.
    public func run(onEvent: @escaping @Sendable (Event) -> Void,
                    until shutdown: @escaping @Sendable () async -> Void) async throws {
        let host = self.host
        let home = self.home.path
        let instance = self.instance
        let code = pairingCode
        let codes = pairingCodes
        let permissions = self.permissions.names
        let variant = host.configuration.variant
        try await host.run(onEvent: { event in
            switch event {
            case .ready(let ready):
                // Every terminal is served: a hand-off keeper can go (issue 0237).
                Task.detached { host.releaseKeeper() }
                Task {
                    let port = ready.apiPort ?? 0
                    let expiresAt = await host.pairing?.windowExpiresAt
                    var line = TestServerReady(address: "127.0.0.1:\(port)", url: "https://127.0.0.1:\(port)", port: port,
                                               pin: host.identity?.pin.hex ?? "", socket: ready.socketPath, pid: getpid(),
                                               instance: instance, home: home, pairingCode: code, pairingCodes: codes,
                                               pairingExpiresAt: expiresAt, variant: variant.rawValue,
                                               version: BelfryVersion.string, permissions: permissions)
                    line.handoffs = host.handoffs.count.withLock { $0 }
                    line.takeBacks = host.handoffs.takeBacks.withLock { $0 }
                    line.lastHandoff = host.handoffs.last.withLock { $0 }
                    line.capabilities = [ServerCapability.testServerHandoff]
                    onEvent(.ready(line))
                }
            case .pairing(let pairing):
                onEvent(.pairing(pairing))
            default:
                break
            }
        }, until: shutdown)
    }

    /// Hangs up every running terminal and waits up to `grace` for them to end; kills the rest.
    public func endTerminals(grace: Duration = .seconds(2)) async {
        let provider = host.provider
        let client = ClientIdentity.local("belfry-test-server")
        for terminal in await provider.terminals() where terminal.state == .running {
            try? await provider.terminate(terminal.id, by: client)
        }
        let clock = ContinuousClock()
        let deadline = clock.now + grace
        while clock.now < deadline, await provider.terminals().contains(where: { $0.state == .running }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        for terminal in await provider.terminals() where terminal.state == .running {
            try? await provider.signal(terminal.id, SIGKILL, by: client)
        }
    }

    /// Deletes the home and everything in it.
    public func removeHome() throws {
        try FileManager.default.removeItem(at: home)
    }
}

/// `belfry-host test-server`: the executable around `TestServer`.
public enum TestServerMain {
    public static func run(variant: BelfryVariant, arguments: [String]) async -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let name = "\(variant.hostExecutableName) test-server"
        let options: TestServerOptions
        do {
            options = try TestServerOptions.parse(arguments)
        } catch .help {
            print(TestServerOptions.usage(variant))
            exit(0)
        } catch .version {
            print("\(variant.hostExecutableName) \(BelfryVersion.string)")
            exit(0)
        } catch {
            fail(name, "\(error)\n\(TestServerOptions.usage(variant))")
        }
        // Close-on-exec at once: nothing this image spawns may hold the keeper's channel.
        if let keeper = options.handoffKeeper { _ = fcntl(keeper.channel, F_SETFD, FD_CLOEXEC) }
        // First, so the state file is closed whatever happens next.
        var handedOff = options.adoptFD.map { Handoff.readState(fd: $0) }
        var recovered: HandoffKeeper.Taken?
        let server: TestServer
        do {
            var shell = ShellProvider.Configuration.currentUser()
            if let folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(),
               FileManager.default.isExecutableFile(atPath: folder.appendingPathComponent(variant.cliExecutableName).path) {
                BelfryHost.addCLI(at: folder.appendingPathComponent(variant.cliExecutableName).path, to: &shell.environment)
            }
            let registry = BelfryInstanceRegistry.current()
            if let handedOff {
                server = try TestServer(continuing: handedOff, hostPID: getpid(), resuming: nil, variant: variant,
                                        registry: registry, shell: shell)
            } else if let resume = options.resume {
                // Checked before anything in it is touched; the state must name it again.
                try TestServer.checkResumable(resume, registry: registry)
                guard let folder = HandoffKeeper.folder(data: URL(fileURLWithPath: TestServer.canonical(resume.path)), create: false) else {
                    throw TestServerError.resume("\(resume.path) has no private run folder")
                }
                let (taken, notes) = HandoffKeeper.take(from: folder)
                notes.forEach { FileHandle.standardError.write(Data("\(name): \($0)\n".utf8)) }
                guard let taken else { throw TestServerError.resume("no hand-off keeper holds terminals in \(resume.path)") }
                recovered = taken
                let state = Handoff.readState(fd: taken.stateFD)
                handedOff = state
                server = try TestServer(continuing: state, hostPID: taken.hostPID, resuming: resume, variant: variant,
                                        registry: registry, shell: shell)
            } else {
                server = try TestServer(options: options, variant: variant, registry: registry, shell: shell)
            }
        } catch {
            // A keeper whose terminals were taken keeps them for the next start when this one ends.
            fail(name, "\(error)")
        }
        BelfryLogging.configure(subsystem: BelfryInstance.logSubsystem(server.instance))
        if let handedOff {
            let adoption = await server.host.adopt(handedOff, recovered: recovered)
            let how = recovered.map { "taken back from hand-off keeper \($0.keeper.pid) (host pid \($0.hostPID) ended before it served)" }
                ?? "handed off"
            FileHandle.standardError.write(Data(("\(name): \(how): \(adoption.running.count) running and \(adoption.ended.count) ended "
                + "terminals adopted" + (adoption.failed.isEmpty ? "" : "; \(adoption.failed.count) failed") + "\n").utf8))
            if options.adoptFD != nil, let failure = options.failNextHandoff {
                BelfryHostMain.failForTests(after: "adopt", failure: failure)
            }
        }
        if let keeper = options.handoffKeeper ?? recovered?.keeper { server.host.holdKeeper(keeper) }

        let stop = StopSignal()
        signal(SIGPIPE, SIG_IGN)
        signal(SIGUSR1, SIG_IGN)
        let sources = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { stop.fire() }
            source.resume()
            return source
        }
        if options.exitsWithStdin {
            Thread.detachNewThread {
                while (try? FileHandle.standardInput.read(upToCount: 4096))?.isEmpty == false {}
                stop.fire()
            }
        }
        let json = options.json
        var failure: String?
        while true {
            do {
                try await server.run(onEvent: { event in
                    switch event {
                    case .ready(let ready):
                        if json {
                            FileHandle.standardOutput.write((try? ready.jsonLine()) ?? Data())
                        } else {
                            print(readyText(ready, cli: variant.cliExecutableName))
                        }
                    case .pairing(let event):
                        FileHandle.standardError.write(Data("\(name): \(pairingText(event))\n".utf8))
                    }
                }, until: { await stop.wait() })
            } catch {
                failure = "\(error)"
                break
            }
            guard let executable = server.host.pendingHandoff else { break }
            FileHandle.standardError.write(Data("\(name): handing off to \(executable)\n".utf8))
            let why = await server.host.execHandoff(arguments: ["test-server"] + arguments)
            FileHandle.standardError.write(Data("\(name): hand-off failed: \(why); serving on\n".utf8))
            await server.host.provider.republish()
        }
        await server.endTerminals()
        do {
            try server.removeHome()
        } catch {
            failure = (failure.map { $0 + "; " } ?? "") + "can't delete \(server.home.path): \(error)"
        }
        withExtendedLifetime(sources) {}
        if let failure { fail(name, failure, code: 1) }
        FileHandle.standardError.write(Data("\(name): stopped; deleted \(server.home.path)\n".utf8))
        exit(0)
    }

    static func readyText(_ ready: TestServerReady, cli: String) -> String {
        let expires = ready.pairingExpiresAt.map { ISO8601DateFormatter().string(from: $0) } ?? "closed"
        var codes = ""
        if let all = ready.pairingCodes, all.count > 1 {
            codes = "  pairing codes \(all.joined(separator: " ")) (one device each, in this order)\n"
        }
        return """
            Belfry test server \(ready.instance) (pid \(ready.pid))
              address      \(ready.address) (paired-device API, mutual TLS)
              key pin      \(ready.pin)
              socket       \(ready.socket)
              home         \(ready.home) (deleted when it stops)
              pairing code \(ready.pairingCode) (until \(expires))
            \(codes)\
              permissions  \(ready.permissions.map { $0.isEmpty ? "none" : $0.joined(separator: ",") } ?? "default") (the paired device's)
              pair with    \(cli) hosts pair \(ready.address) --pin \(ready.pairingCode) --key-pin \(ready.pin)
            """
    }

    /// Never a PIN: the code was printed once, a replacement is for nobody.
    static func pairingText(_ event: PairingCoordinator.Event) -> String {
        switch event {
        case .opened(let expiresAt): "pairing: window open until \(ISO8601DateFormatter().string(from: expiresAt))"
        case .pinIssued(let request): "pairing: \(LogText.name(request.deviceName)) is pairing"
        case .pinTryFailed(_, let triesLeft): "pairing: wrong PIN, \(triesLeft) tries left"
        case .paired(let device): "pairing: paired \(LogText.name(device.name)) (\(device.pin.hex.prefix(BelfryDiscovery.keyHashPrefixLength))…)"
        case .failed(_, let error): "pairing: failed: \(error)"
        case .closed: "pairing: window closed"
        }
    }

    static func fail(_ name: String, _ message: String, code: Int32 = 2) -> Never {
        FileHandle.standardError.write(Data("\(name): \(message)\n".utf8))
        exit(code)
    }
}
