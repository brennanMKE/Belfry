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

    public init(environment: [String: String], readStandardInput: @escaping @Sendable () -> Data = { Data() },
                readFile: @escaping @Sendable (String) throws -> Data = { try Data(contentsOf: URL(fileURLWithPath: $0)) },
                writePrivateFile: @escaping @Sendable (String, Data) throws -> Void = CLIContext.writePrivateFile,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                connect: @escaping @Sendable (String, String) -> any LocalTierClient = {
                    UnixSocketLocalTierClient(socketPath: $0, client: $1)
                }) {
        self.environment = environment
        self.readStandardInput = readStandardInput
        self.readFile = readFile
        self.writePrivateFile = writePrivateFile
        self.sleep = sleep
        self.connect = connect
    }

    public static func live() -> CLIContext {
        CLIContext(environment: ProcessInfo.processInfo.environment,
                   readStandardInput: { FileHandle.standardInput.readDataToEndOfFile() })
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
    public var stdout: String
    public var stderr: String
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
        var output = ""
        do {
            output = try await dispatch(arguments, context: context)
            return CLIOutput(exitCode: .ok, stdout: output, stderr: "")
        } catch let failure as CLIFailure {
            return CLIOutput(exitCode: failure.code, stdout: "", stderr: "belfry: \(oneLine(failure.message))\n")
        } catch let error as UsageError {
            return CLIOutput(exitCode: .usage, stdout: "", stderr: "belfry: \(oneLine(error.message))\n")
        } catch let error as LocalTierError {
            let code: ExitCode = if case .notFound = error { .notFound } else { .failed }
            return CLIOutput(exitCode: code, stdout: "", stderr: "belfry: \(oneLine(error.message))\n")
        } catch {
            return CLIOutput(exitCode: .failed, stdout: "", stderr: "belfry: \(oneLine("\(error)"))\n")
        }
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func dispatch(_ arguments: [String], context: CLIContext) async throws -> String {
        guard let name = arguments.first else {
            throw UsageError("no verb; run `belfry capabilities`")
        }
        if name == "--help" || name == "-h" { return Verbs.capabilities }
        guard let verb = Verbs.named(name) else { throw UsageError("unknown verb \(name); run `belfry capabilities`") }
        let parsed = try ArgumentParser.parse(Array(arguments.dropFirst()), flags: verb.flags + Verbs.globalFlags)
        if parsed.has("help") { return Verbs.help(for: verb) }
        let json = parsed.has("json")

        switch verb.name {
        case "capabilities":
            return json ? try encode(Verbs.all) : Verbs.capabilities
        case "help":
            guard let topic = parsed.positionals.first else { return Verbs.capabilities }
            guard let spec = Verbs.named(topic) else { throw UsageError("unknown verb \(topic)") }
            return Verbs.help(for: spec)
        case "context":
            let text = Verbs.context(terminalID: context.environment[BelfryEnvironment.terminalID])
            return json ? try encode(["text": text]) : text
        default:
            break
        }

        guard let socket = parsed.value("socket") ?? context.environment[socketEnvironment], !socket.isEmpty else {
            throw UsageError("no server: pass --socket <path> or set BELFRY_SOCKET")
        }
        let clientName = context.environment[clientEnvironment] ?? defaultClient
        guard TerminalCreator.isValidLocalClient(clientName) else {
            throw UsageError("BELFRY_CLIENT must be 1 to 64 bytes of [a-z0-9._-]")
        }
        let command = Command(parsed: parsed, json: json, context: context,
                              client: context.connect(socket, clientName))
        return try await command.run(verb.name)
    }

    static func encode(_ value: some Encodable) throws -> String {
        String(decoding: try BelfryJSON.encoder().encode(value), as: UTF8.self) + "\n"
    }
}
