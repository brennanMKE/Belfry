// BelfryCLI.swift

import BelfryProtocol
import Foundation

public enum ExitCode: Int32, Sendable {
    case ok = 0
    case failed = 1
    case usage = 2
    case notFound = 3
    case timedOut = 4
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
                lineage: @escaping @Sendable () -> [Int32] = { ProcessAncestry.lineage(of: getpid()) }) {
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

    public static func live(variant: BelfryVariant = .prod, launchd: any LaunchdControl = UnavailableLaunchd()) -> CLIContext {
        CLIContext(environment: ProcessInfo.processInfo.environment, variant: variant,
                   readStandardInput: { FileHandle.standardInput.readDataToEndOfFile() },
                   isInteractive: { isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 },
                   write: { text in
                       FileHandle.standardOutput.write(Data(text.utf8))
                   },
                   readLine: { await Task.detached { Swift.readLine(strippingNewline: true) }.value },
                   launchd: launchd, stopper: SignalStopper(), appOpener: WorkspaceAppOpener())
    }

    @Sendable public static func writePrivateFile(_ path: String, _ data: Data) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw LocalTierError.failed("can't create \(path): \(String(cString: strerror(errno)))") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
    }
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

struct CLIFailure: Error {
    var code: ExitCode
    var message: String
}

public enum BelfryCLI {
    public static let clientEnvironment = "BELFRY_CLIENT"
    public static let socketEnvironment = "BELFRY_SOCKET"
    public static let defaultClient = "belfry"
    public static let defaultTimeout: Duration = .seconds(60)

    public static func run(_ arguments: [String], context: CLIContext) async -> CLIOutput {
        let name = context.cliName
        do {
            return CLIOutput(exitCode: .ok, stdoutData: try await dispatch(arguments, context: context), stderr: "")
        } catch let failure as CLIFailure {
            return CLIOutput(exitCode: failure.code, stdout: "", stderr: "\(name): \(oneLine(failure.message))\n")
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
    public static func main(variant: BelfryVariant, launchd: any LaunchdControl = UnavailableLaunchd()) async -> Never {
        BelfryLogging.configure(subsystem: variant.logSubsystem)
        let result = await run(Array(CommandLine.arguments.dropFirst()), context: .live(variant: variant, launchd: launchd))
        FileHandle.standardOutput.write(result.stdoutData)
        FileHandle.standardError.write(Data(result.stderr.utf8))
        exit(result.exitCode.rawValue)
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func dispatch(_ arguments: [String], context: CLIContext) async throws -> Data {
        let cli = context.cliName
        let capabilities = Verbs.capabilities(cli: cli, defaultSocket: context.defaultSocket)
        guard let name = arguments.first else {
            throw UsageError("no verb; run `\(cli) capabilities`")
        }
        if name == "--help" || name == "-h" { return Data(capabilities.utf8) }
        guard let verb = Verbs.named(name) else { throw UsageError("unknown verb \(name); run `\(cli) capabilities`") }
        var rest = Array(arguments.dropFirst())
        // `devices permissions <pin> -mcp`: a permission to take away, not a flag.
        let edits = verb.name == "devices" ? rest.filter(Command.isPermissionEdit) : []
        rest.removeAll(where: { verb.name == "devices" && Command.isPermissionEdit($0) })
        var parsed = try ArgumentParser.parse(rest, flags: verb.flags + Verbs.globalFlags)
        parsed.positionals += edits
        if parsed.has("help") { return Data(Verbs.help(for: verb, cli: cli).utf8) }
        let json = parsed.has("json")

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

        let explicit = parsed.value("socket") ?? context.environment[socketEnvironment]
        let socket = explicit.flatMap { $0.isEmpty ? nil : $0 } ?? context.defaultSocket
        var clientName = context.environment[clientEnvironment] ?? defaultClient
        if Command.needsPerson(verb.name, parsed) {
            guard context.isInteractive() else {
                throw CLIFailure(code: .failed,
                                 message: "`\(cli) \(verb.name)` needs a person: run it in a terminal on this Mac (stdin and stdout a terminal)")
            }
            clientName = BelfryLocalAdmin.client
        }
        if verb.name == "handoff" || (verb.name == "server" && parsed.positionals.first == "restart") {
            clientName = BelfryLocalAdmin.client
        }
        guard TerminalCreator.isValidLocalClient(clientName) else {
            throw UsageError("BELFRY_CLIENT must be 1 to 64 bytes of [a-z0-9._-]")
        }
        let command = Command(parsed: parsed, json: json, context: context,
                              client: context.connect(socket, clientName))
        switch verb.name {
        case "server": return Data(try await command.server(socket: socket).utf8)
        case "app": return Data(try await command.app().utf8)
        default: return try await command.run(verb.name)
        }
    }

    static func encode(_ value: some Encodable) throws -> String {
        String(decoding: try BelfryJSON.encoder().encode(value), as: UTF8.self) + "\n"
    }
}
