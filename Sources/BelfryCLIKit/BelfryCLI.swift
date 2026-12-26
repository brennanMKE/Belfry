// BelfryCLI.swift

import BelfryProtocol
import Foundation

public enum ExitCode: Int32, Sendable {
    case ok = 0
    case failed = 1
    case usage = 2
    case notFound = 3
    case timedOut = 4
    /// `send --if-uncontrolled` found another client in control and typed nothing (issue 0257).
    case controlled = 5
}

/// What the CLI reads from and does to the world, so tests can stand in for it.
public struct CLIContext: Sendable {
    public var environment: [String: String]
    public var readStandardInput: @Sendable () -> Data
    public var readFile: @Sendable (String) throws -> Data
    /// Creates a new file with mode 0600; fails if it exists.
    public var writePrivateFile: @Sendable (String, Data) throws -> Void
    public var sleep: @Sendable (Duration) async throws -> Void
    public var connect: @Sendable (_ socketPath: String, _ client: String) -> any LocalTierClient
    /// The time `list` measures idle time from.
    public var now: @Sendable () -> Date
    /// Which build runs: its executable name and default socket. Set by the entry point
    /// (`belfry` is `.prod`, `belfry-beta` `.beta`), never by a flag.
    public var variant: BelfryVariant
    /// The socket used when neither `--socket` nor `BELFRY_SOCKET` names one.
    public var defaultSocket: String
    /// Whether a person is at the keyboard: stdin and stdout are a terminal. `pair` and device
    /// changes need it.
    public var isInteractive: @Sendable () -> Bool
    /// Writes to stdout at once, for `pair`'s running conversation.
    public var write: @Sendable (String) -> Void
    /// One line typed on stdin, nil at its end.
    public var readLine: @Sendable () async -> String?
    /// `server start`'s launchd: the executables pass BelfryShell's `Launchctl`.
    public var launchd: any LaunchdControl
    /// `server stop`'s signal: the executables pass `SignalStopper`.
    public var stopper: any ServerStopper
    /// `app open`'s Launch Services.
    public var appOpener: any AppOpener
    /// This process and its parents, to tell whether it runs inside an agent terminal.
    public var lineage: @Sendable () -> [Int32]
    /// The machine's instances (issue 0096): `BELFRY_INSTANCES_DIR`, else the platform's default.
    public var registry: BelfryInstanceRegistry
    /// `instance create --install` and `instance remove`: BelfryShell's LaunchAgent or systemd manager.
    public var services: any InstanceServiceManager
    /// `urls`: `tailscale status --json` and `tailscale serve status --json`, read only.
    public var tailscale: @Sendable () async -> TailscaleSnapshot
    /// This machine's Bonjour name, without `.local`.
    public var localHostName: @Sendable () -> String?
    /// Whether `<localHostName>.local` resolves for other devices (Bonjour): macOS, not Linux.
    public var hasBonjour: Bool
    /// This machine's interface addresses (`getifaddrs`), for the addresses `pair` and `urls` print.
    public var interfaceAddresses: @Sendable () -> [InterfaceAddress]
    /// Ctrl-C while `pair` waits: each SIGINT, caught only while the stream is iterated. `pair`
    /// closes the pairing window on the first; the default never yields.
    public var interrupts: @Sendable () -> AsyncStream<Void>
    /// Whether something accepts connections on 127.0.0.1 at a port (`instances` tells an old
    /// host without a socket from a stopped one).
    public var portListening: @Sendable (UInt16) -> Bool
    /// `instance create --install`'s belfry-host: the one beside this executable.
    public var hostExecutable: String?
    /// `hosts`, `attach`, `control`, `observe` and `list --host` (issue 0143); nil where the
    /// platform has no paired-device client.
    public var remote: (any RemoteVerbRunner)?
    /// Whether this machine has a Belfry server set up (issue 0157); without one, the verbs that
    /// need it say so and `list` lists the default paired host's terminals. Tests default to yes.
    public var hasLocalServer: @Sendable () -> Bool
    /// The folder `project add` takes as the Project's.
    public var currentDirectory: @Sendable () -> String
    /// `test-server`: becomes the given executable with the given arguments; returns only on
    /// failure, with its errno. The executables pass BelfryShell's `Handoff.exec`.
    public var exec: @Sendable (_ executable: String, _ arguments: [String]) -> Int32

    public init(environment: [String: String], variant: BelfryVariant = .prod, defaultSocket: String? = nil,
                readStandardInput: @escaping @Sendable () -> Data = { Data() },
                readFile: @escaping @Sendable (String) throws -> Data = { try Data(contentsOf: URL(fileURLWithPath: $0)) },
                writePrivateFile: @escaping @Sendable (String, Data) throws -> Void = CLIContext.writePrivateFile,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                connect: @escaping @Sendable (String, String) -> any LocalTierClient = {
                    UnixSocketLocalTierClient(socketPath: $0, client: $1)
                },
                now: @escaping @Sendable () -> Date = { Date() },
                isInteractive: @escaping @Sendable () -> Bool = { false },
                write: @escaping @Sendable (String) -> Void = { _ in },
                readLine: @escaping @Sendable () async -> String? = { nil },
                launchd: any LaunchdControl = UnavailableLaunchd(),
                stopper: any ServerStopper = RefusingStopper(),
                appOpener: any AppOpener = UnavailableAppOpener(),
                lineage: @escaping @Sendable () -> [Int32] = { ProcessAncestry.lineage(of: getpid()) },
                registry: BelfryInstanceRegistry? = nil,
                services: any InstanceServiceManager = UnavailableServiceManager(),
                tailscale: @escaping @Sendable () async -> TailscaleSnapshot = { TailscaleSnapshot() },
                localHostName: @escaping @Sendable () -> String? = { nil },
                hasBonjour: Bool = CLIContext.platformHasBonjour,
                interfaceAddresses: @escaping @Sendable () -> [InterfaceAddress] = { [] },
                interrupts: @escaping @Sendable () -> AsyncStream<Void> = { AsyncStream { $0.finish() } },
                portListening: @escaping @Sendable (UInt16) -> Bool = { _ in false },
                hostExecutable: String? = nil, remote: (any RemoteVerbRunner)? = nil,
                hasLocalServer: @escaping @Sendable () -> Bool = { true },
                currentDirectory: @escaping @Sendable () -> String = { FileManager.default.currentDirectoryPath },
                exec: @escaping @Sendable (String, [String]) -> Int32 = { _, _ in ENOSYS }) {
        self.currentDirectory = currentDirectory
        self.exec = exec
        self.remote = remote
        self.hasLocalServer = hasLocalServer
        self.registry = registry ?? .current(environment: environment)
        self.services = services
        self.tailscale = tailscale
        self.localHostName = localHostName
        self.hasBonjour = hasBonjour
        self.interfaceAddresses = interfaceAddresses
        self.interrupts = interrupts
        self.portListening = portListening
        self.hostExecutable = hostExecutable
        self.environment = environment
        self.readStandardInput = readStandardInput
        self.readFile = readFile
        self.writePrivateFile = writePrivateFile
        self.sleep = sleep
        self.connect = connect
        self.now = now
        self.variant = variant
        self.defaultSocket = defaultSocket ?? variant.socketPath
        self.isInteractive = isInteractive
        self.write = write
        self.readLine = readLine
        self.launchd = launchd
        self.stopper = stopper
        self.appOpener = appOpener
        self.lineage = lineage
    }

    public var cliName: String { variant.cliExecutableName }

    #if os(macOS)
    public static let platformHasBonjour = true
    #else
    public static let platformHasBonjour = false
    #endif

    public static func live(variant: BelfryVariant = .prod, launchd: any LaunchdControl = UnavailableLaunchd(),
                            services: any InstanceServiceManager = UnavailableServiceManager(),
                            tailscale: @escaping @Sendable () async -> TailscaleSnapshot = { TailscaleSnapshot() },
                            remote: (any RemoteVerbRunner)? = nil,
                            exec: @escaping @Sendable (String, [String]) -> Int32 = { _, _ in ENOSYS }) -> CLIContext {
        let environment = ProcessInfo.processInfo.environment
        let registry = BelfryInstanceRegistry.current(environment: environment)
        let socket = (try? registry.instance(variant.defaultInstance))??.socketPath
        #if canImport(AppKit)
        let appOpener: any AppOpener = WorkspaceAppOpener()
        #else
        let appOpener: any AppOpener = UnavailableAppOpener()
        #endif
        return CLIContext(environment: environment, variant: variant, defaultSocket: socket,
                   readStandardInput: { FileHandle.standardInput.readDataToEndOfFile() },
                   isInteractive: { isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 },
                   write: { text in
                       FileHandle.standardOutput.write(Data(text.utf8))
                   },
                   readLine: { await Task.detached { Swift.readLine(strippingNewline: true) }.value },
                   launchd: launchd, stopper: SignalStopper(), appOpener: appOpener, registry: registry,
                   services: services, tailscale: tailscale, localHostName: LocalHost.bonjourName,
                   interfaceAddresses: { NetworkInterfaces.current() }, interrupts: CLIContext.sigints,
                   portListening: LocalHost.isListening, hostExecutable: LocalHost.sibling(variant.hostExecutableName),
                   remote: remote,
                   hasLocalServer: { ClientOnly.localServerExists(registry: registry, defaultSocket: socket ?? variant.socketPath) },
                   exec: exec)
    }

    /// SIGINT as a stream: ignored by the default handler while iterated, restored after.
    @Sendable public static func sigints() -> AsyncStream<Void> {
        AsyncStream { continuation in
            signal(SIGINT, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            source.setEventHandler { continuation.yield() }
            source.resume()
            let box = SignalSourceBox(source)
            continuation.onTermination = { _ in
                box.source.cancel()
                signal(SIGINT, SIG_DFL)
            }
        }
    }

    @Sendable public static func writePrivateFile(_ path: String, _ data: Data) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw LocalTierError.failed("can't create \(path): \(String(cString: strerror(errno)))") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
    }
}

private final class SignalSourceBox: @unchecked Sendable {
    let source: any DispatchSourceSignal
    init(_ source: any DispatchSourceSignal) { self.source = source }
}

/// What a run printed and how it exited.
public struct CLIOutput: Sendable, Equatable {
    public var exitCode: ExitCode
    /// Exactly what goes to stdout; `output --raw` bytes need not be UTF-8.
    public var stdoutData: Data
    public var stderr: String

    init(exitCode: ExitCode, stdout: String, stderr: String) {
        self.init(exitCode: exitCode, stdoutData: Data(stdout.utf8), stderr: stderr)
    }

    init(exitCode: ExitCode, stdoutData: Data, stderr: String) {
        self.exitCode = exitCode
        self.stdoutData = stdoutData
        self.stderr = stderr
    }

    public var stdout: String { String(decoding: stdoutData, as: UTF8.self) }
}

/// A verb's success that also says one line on stderr (stdout and the exit code are unchanged).
struct CLINotice: Error {
    var message: String
    var stdout: String = ""
}

/// A verb's failure: the exit code and the one line on stderr.
public struct CLIFailure: Error {
    public var code: ExitCode
    public var message: String
    /// What to print on stdout anyway (a `--json` answer that is a failure).
    public var stdout: String

    public init(code: ExitCode, message: String, stdout: String = "") {
        self.code = code
        self.message = message
        self.stdout = stdout
    }
}

public enum BelfryCLI {
    public static let clientEnvironment = "BELFRY_CLIENT"
    public static let socketEnvironment = "BELFRY_SOCKET"
    public static let defaultClient = "belfry"
    public static let defaultTimeout: Duration = .seconds(60)

    public static func run(_ arguments: [String], context: CLIContext) async -> CLIOutput {
        let name = context.cliName
        if arguments.isEmpty {
            // No verb is a usage error, but it prints the verbs (client ones first without a server here).
            let help = (try? await dispatch(["--help"], context: context)) ?? Data()
            return CLIOutput(exitCode: .usage, stdoutData: help, stderr: "")
        }
        do {
            return CLIOutput(exitCode: .ok, stdoutData: try await dispatch(arguments, context: context), stderr: "")
        } catch let notice as CLINotice {
            return CLIOutput(exitCode: .ok, stdout: notice.stdout, stderr: "\(name): \(oneLine(notice.message))\n")
        } catch let failure as CLIFailure {
            return CLIOutput(exitCode: failure.code, stdout: failure.stdout, stderr: "\(name): \(oneLine(failure.message))\n")
        } catch let error as UsageError {
            return CLIOutput(exitCode: .usage, stdout: "", stderr: "\(name): \(oneLine(error.message))\n")
        } catch let error as LocalTierError {
            let code: ExitCode = if case .notFound = error { .notFound } else { .failed }
            return CLIOutput(exitCode: code, stdout: "", stderr: "\(name): \(oneLine(error.message))\n")
        } catch {
            return CLIOutput(exitCode: .failed, stdout: "", stderr: "\(name): \(oneLine("\(error)"))\n")
        }
    }

    /// The whole executable for `variant`: runs the arguments, writes the output, exits.
    public static func main(variant: BelfryVariant, launchd: any LaunchdControl = UnavailableLaunchd(),
                            services: any InstanceServiceManager = UnavailableServiceManager(),
                            tailscale: @escaping @Sendable () async -> TailscaleSnapshot = { TailscaleSnapshot() },
                            remote: (any RemoteVerbRunner)? = nil,
                            exec: @escaping @Sendable (String, [String]) -> Int32 = { _, _ in ENOSYS }) async -> Never {
        BelfryLogging.configure(subsystem: variant.logSubsystem)
        let result = await run(Array(CommandLine.arguments.dropFirst()),
                               context: .live(variant: variant, launchd: launchd, services: services, tailscale: tailscale,
                                              remote: remote, exec: exec))
        FileHandle.standardOutput.write(result.stdoutData)
        FileHandle.standardError.write(Data(result.stderr.utf8))
        exit(result.exitCode.rawValue)
    }

    static func oneLine(_ text: String) -> String {
        DisplayText.oneLine(text)
    }

    private static func dispatch(_ arguments: [String], context: CLIContext) async throws -> Data {
        let cli = context.cliName
        var arguments = arguments
        var leadingInstance: String?
        if let first = arguments.first, first == "--instance" || first.hasPrefix("--instance=") {
            if first == "--instance" {
                guard arguments.count > 1 else { throw UsageError("--instance needs <tag>") }
                leadingInstance = arguments[1]
                arguments.removeFirst(2)
            } else {
                leadingInstance = String(first.dropFirst("--instance=".count))
                arguments.removeFirst()
            }
        }
        // `$BROWSER <url>` (issue 0168): a bare http(s) link is `open <url>`.
        if let first = arguments.first, Command.looksLikeLink(first) { arguments.insert("open", at: 0) }
        let env = context.environment
        let targetsServer = leadingInstance != nil || [socketEnvironment, BelfryInstanceRegistry.instanceEnvironment]
            .contains { env[$0].map { !$0.isEmpty } ?? false }
        var capabilities: String {
            let clientOnly = !targetsServer && context.remote != nil && !context.hasLocalServer()
            return Verbs.capabilities(cli: cli, defaultSocket: context.defaultSocket,
                                      clientOnly: clientOnly ? ClientOnly.machine(context) : nil)
        }
        guard let name = arguments.first else {
            throw UsageError("no verb; run `\(cli) capabilities`")
        }
        if name == "--help" || name == "-h" { return Data(capabilities.utf8) }
        if name == "--version" || name == "-v" { return Data("\(cli) \(BelfryVersion.string)\n".utf8) }
        guard let verb = Verbs.named(name) else { throw UsageError("unknown verb \(name); run `\(cli) capabilities`") }
        var rest = Array(arguments.dropFirst())
        if verb.name == "test-server" { return try testServer(rest, verb: verb, leadingInstance: leadingInstance, context: context) }
        // `devices permissions <pin> -mcp`: a permission to take away, not a flag.
        let edits = verb.name == "devices" ? rest.filter(Command.isPermissionEdit) : []
        rest.removeAll(where: { verb.name == "devices" && Command.isPermissionEdit($0) })
        var parsed = try ArgumentParser.parse(rest, flags: verb.flags + Verbs.globalFlags)
        parsed.positionals += edits
        if parsed.has("help") { return Data(Verbs.help(for: verb, cli: cli).utf8) }
        let json = parsed.has("json")
        if let leadingInstance {
            if parsed.value("instance") != nil { throw UsageError("--instance given twice") }
            parsed.values["instance"] = [leadingInstance]
        }

        switch verb.name {
        case "capabilities":
            return Data((json ? try encode(Verbs.all(cli: cli)) : capabilities).utf8)
        case "help":
            guard let topic = parsed.positionals.first else { return Data(capabilities.utf8) }
            guard let spec = Verbs.named(topic) else { throw UsageError("unknown verb \(topic)") }
            return Data(Verbs.help(for: spec, cli: cli).utf8)
        case "context":
            let text = Verbs.context(terminalID: context.environment[BelfryEnvironment.terminalID], cli: cli)
            return Data((json ? try encode(["text": text]) : text).utf8)
        default:
            break
        }

        var dataRequest: DataVerbRequest?
        if verb.name == "data" {
            let request = try DataVerbRequest(parsed, cli: cli)
            guard let remote = context.remote else {
                throw CLIFailure(code: .failed, message: "`\(cli) data` needs macOS (it reads through this machine's paired-device client)")
            }
            let picksLocal = targetsServer || parsed.value("socket").map { !$0.isEmpty } ?? false || parsed.value("instance") != nil
            if let host = parsed.value("host") {
                if picksLocal { throw UsageError("--host reads a paired host; --socket and --instance pick a server here") }
                try await remote.data(request, target: .paired(host), context: context)
                return Data()
            }
            if !picksLocal, !context.hasLocalServer() {
                try await remote.data(request, target: .paired(nil), context: context)
                return Data()
            }
            dataRequest = request
        }
        if RemoteVerbs.isRemote(verb.name, parsed) {
            guard let remote = context.remote else {
                throw CLIFailure(code: .failed, message: "`\(cli) \(verb.name)` with another machine needs macOS")
            }
            return try await remote.run(verb.name, parsed, json: json, context: context)
        }
        let flagInstance = parsed.value("instance")
        let envInstance = context.environment[BelfryInstanceRegistry.instanceEnvironment].flatMap { $0.isEmpty ? nil : $0 }
        let explicitSocket = parsed.value("socket").map { !$0.isEmpty } ?? false
        if !targetsServer, !explicitSocket, flagInstance == nil, ClientOnly.needsLocalServer(verb.name), !context.hasLocalServer() {
            if verb.name == "list" { return try await ClientOnly.listDefaultHost(parsed, json: json, context: context) }
            throw ClientOnly.refusal(verb.name, parsed: parsed, context: context)
        }
        if parsed.has("detached") { throw UsageError("--detached needs --host") }

        func socketPath(of tag: String) throws -> String {
            do {
                guard let instance = try context.registry.instance(tag) else {
                    throw CLIFailure(code: .notFound, message: "no instance \(tag); `\(cli) instances` lists them")
                }
                return instance.socketPath
            } catch let error as BelfryInstanceRegistry.Error {
                throw UsageError(error.description)
            }
        }
        let socket: String
        if let path = parsed.value("socket").flatMap({ $0.isEmpty ? nil : $0 }) {
            socket = path
        } else if let flagInstance {
            socket = try socketPath(of: flagInstance)
        } else if let path = context.environment[socketEnvironment].flatMap({ $0.isEmpty ? nil : $0 }) {
            socket = path
        } else if let envInstance {
            socket = try socketPath(of: envInstance)
        } else {
            socket = context.defaultSocket
        }
        let instance = flagInstance ?? envInstance ?? context.variant.defaultInstance
        var clientName = context.environment[clientEnvironment] ?? defaultClient
        if Command.needsPerson(verb.name, parsed) {
            guard context.isInteractive() else {
                throw CLIFailure(code: .failed,
                                 message: "`\(cli) \(verb.name)` needs a person: run it in a terminal on this machine (stdin and stdout a terminal)")
            }
            clientName = BelfryLocalAdmin.client
        }
        if verb.name == "handoff" || (verb.name == "server" && parsed.positionals.first == "restart") {
            clientName = BelfryLocalAdmin.client
        }
        guard TerminalCreator.isValidLocalClient(clientName) else {
            throw UsageError("BELFRY_CLIENT must be 1 to 64 bytes of [a-z0-9._-]")
        }
        if let dataRequest, let remote = context.remote {
            let report: BelfryStatusReport
            do {
                report = try await context.connect(socket, clientName).serverStatus()
            } catch let error as LocalTierError {
                throw CLIFailure(code: .failed, message: "can't reach the server here: \(error.message); start it, or pass --host <name>")
            }
            try await remote.data(dataRequest, target: .local(try LocalDataServer.from(report, cli: cli)), context: context)
            return Data()
        }
        let command = Command(parsed: parsed, json: json, context: context,
                              client: context.connect(socket, clientName), instance: instance, clientName: clientName)
        switch verb.name {
        case "instances": return Data(try await command.instances().utf8)
        case "urls": return Data(try await command.urls(only: flagInstance).utf8)
        case "instance": return Data(try await command.instanceVerb().utf8)
        case "server": return Data(try await command.server(socket: socket).utf8)
        case "app": return Data(try await command.app().utf8)
        default: return try await command.run(verb.name)
        }
    }

    /// `test-server` is belfry-host's (issue 0215): this process becomes the belfry-host beside it,
    /// which takes and checks the flags, so its JSON line and its lifetime are the server's own.
    static func testServer(_ arguments: [String], verb: VerbSpec, leadingInstance: String?, context: CLIContext) throws -> Data {
        let cli = context.cliName
        if arguments.contains("--help") || arguments.contains("-h") { return Data(Verbs.help(for: verb, cli: cli).utf8) }
        if leadingInstance != nil { throw UsageError("test-server makes its own instance: pass --instance test-<name> after the verb") }
        guard let host = context.hostExecutable else {
            throw CLIFailure(code: .failed, message: "no \(context.variant.hostExecutableName) beside this \(cli): test-server runs it")
        }
        let code = context.exec(host, ["test-server"] + arguments)
        throw CLIFailure(code: .failed, message: "can't run \(host): \(String(cString: strerror(code)))")
    }

    static func encode(_ value: some Encodable) throws -> String {
        String(decoding: try BelfryJSON.encoder().encode(value), as: UTF8.self) + "\n"
    }
}
