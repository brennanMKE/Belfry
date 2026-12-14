// Remote.swift

import BelfryProtocol
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The verbs that reach another machine's server as a paired device (issue 0143): `hosts`,
/// `attach`, `control`, `observe`, and `list --host`. The executable supplies them on macOS,
/// where `BelfryClient` runs; elsewhere they are refused.
public protocol RemoteVerbRunner: Sendable {
    func run(_ verb: String, _ parsed: ParsedArguments, json: Bool, context: CLIContext) async throws -> Data
}

public enum RemoteVerbs {
    public static let names: Set<String> = ["hosts", "attach", "control", "observe"]

    /// Whether this run goes to a paired host rather than this machine's server.
    public static func isRemote(_ verb: String, _ parsed: ParsedArguments) -> Bool {
        names.contains(verb) || (verb == "list" && parsed.value("host") != nil)
    }

    /// Where the CLI keeps its paired hosts and device key: `BELFRY_CLI_HOME`, else
    /// `<Application Support>/<bundle id>.cli`, apart from any server's data folder.
    public static func home(variant: BelfryVariant, environment: [String: String]) -> URL {
        if let path = environment["BELFRY_CLI_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(variant.bundleIdentifier + ".cli", isDirectory: true)
    }
}

/// A server this CLI paired with: where it is and the key it must present.
public struct RemoteHost: Codable, Sendable, Equatable {
    public var name: String
    public var url: URL
    /// The server's `KeyPin`, hex. The only thing about the server that is trusted.
    public var keyHash: String
    public var pairedAt: Date

    public init(name: String, url: URL, keyHash: String, pairedAt: Date) {
        self.name = name
        self.url = url
        self.keyHash = keyHash
        self.pairedAt = pairedAt
    }
}

/// `hosts.json` in the CLI's home: the paired hosts and which one `--host` defaults to.
public struct RemoteHosts: Codable, Sendable, Equatable {
    public var hosts: [RemoteHost] = []
    public var defaultHost: String?

    public init(hosts: [RemoteHost] = [], defaultHost: String? = nil) {
        self.hosts = hosts
        self.defaultHost = defaultHost
    }

    public static func load(from folder: URL) throws -> RemoteHosts {
        let url = folder.appendingPathComponent("hosts.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return RemoteHosts() }
        do {
            return try BelfryJSON.decoder().decode(RemoteHosts.self, from: Data(contentsOf: url))
        } catch {
            throw CLIFailure(code: .failed, message: "can't read \(url.path)")
        }
    }

    /// Writes `hosts.json` (0600) in `folder` (0700), replacing it in one step.
    public func save(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent("hosts.json")
        let temporary = folder.appendingPathComponent(".hosts.json.\(getpid())")
        try? FileManager.default.removeItem(at: temporary)
        try CLIContext.writePrivateFile(temporary.path, try BelfryJSON.encoder().encode(self))
        guard rename(temporary.path, url.path) == 0 else {
            throw CLIFailure(code: .failed, message: "can't write \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    /// `name`, else the default host, else the only one.
    public func resolve(_ name: String?, cli: String) throws -> RemoteHost {
        if let name {
            guard let host = hosts.first(where: { $0.name == name }) else {
                throw CLIFailure(code: .notFound, message: "no paired host \(name); `\(cli) hosts` lists them")
            }
            return host
        }
        if let preferred = defaultHost, let host = hosts.first(where: { $0.name == preferred }) { return host }
        if hosts.count == 1 { return hosts[0] }
        if hosts.isEmpty { throw CLIFailure(code: .failed, message: "no paired hosts; pair one with `\(cli) hosts pair <address>`") }
        throw UsageError("which host? pass --host, or set one with `\(cli) hosts default <name>`")
    }

    /// Adds or replaces the host of that name; the first one becomes the default.
    public mutating func upsert(_ host: RemoteHost) {
        hosts.removeAll { $0.name == host.name }
        hosts.append(host)
        hosts.sort { $0.name < $1.name }
        if defaultHost == nil { defaultHost = host.name }
    }
}

public enum HostAddress {
    /// `https://host:port` from what a person types: a URL, `host:port`, `[v6]:port` or a bare
    /// host (the variant's API port). Only https: cleartext would check no key.
    public static func url(_ text: String, defaultPort: UInt16) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw UsageError("no address") }
        var candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard var components = URLComponents(string: candidate), components.host?.isEmpty == false else {
            throw UsageError("not an address: \(text)")
        }
        guard components.scheme?.lowercased() == "https" else { throw UsageError("only https addresses: \(text)") }
        if components.port == nil { components.port = Int(defaultPort) }
        components.path = ""
        components.query = nil
        components.fragment = nil
        candidate = components.string ?? candidate
        guard let url = URL(string: candidate) else { throw UsageError("not an address: \(text)") }
        return url
    }
}

/// Which terminal `control 2` or `observe 1a2b3c` means: a number matches `TerminalInfo.number`,
/// anything else an id.
public enum TerminalSelector {
    public static func find(_ selector: String, in terminals: [TerminalInfo], host: String) throws -> TerminalInfo {
        if let number = Int(selector) {
            if let match = terminals.first(where: { $0.number == number }) { return match }
            throw CLIFailure(code: .notFound, message: "no terminal \(number) on \(host)")
        }
        if let match = terminals.first(where: { $0.id == selector }) { return match }
        throw CLIFailure(code: .notFound, message: "no terminal \(selector) on \(host)")
    }

    /// The table `list --host` prints, by number.
    public static func table(_ terminals: [TerminalInfo], now: Date) -> String {
        let rows = terminals.sorted { ($0.number ?? Int.max, $0.createdAt) < ($1.number ?? Int.max, $1.createdAt) }.map { terminal in
            let state: String = switch terminal.state {
            case .running: terminal.controller == nil ? "detached" : "controlled"
            case .exited(let code): "exited \(code)"
            }
            return [terminal.number.map(String.init) ?? "-", terminal.id, state,
                    terminal.controller.map(Format.oneLine) ?? "-", String(terminal.observerCount),
                    Format.idle(terminal, now: now), Format.oneLine(terminal.description ?? terminal.title)]
        }
        guard !rows.isEmpty else { return "" }
        return ([["#", "ID", "STATE", "CONTROLLER", "OBSERVERS", "IDLE", "TITLE"]] + rows)
            .map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n"
    }
}

/// The ssh-style escape in an attached terminal's input (issue 0143): at the start of a line,
/// `~.` detaches and `~~` sends one `~`. Anything else after a `~` sends both.
public struct DetachEscape: Sendable {
    public enum Result: Equatable, Sendable {
        /// Send these bytes (maybe none).
        case send([UInt8])
        /// Detach; send these first.
        case detach([UInt8])
    }

    private var atLineStart = true
    private var sawTilde = false

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> Result {
        var out: [UInt8] = []
        for byte in bytes {
            if sawTilde {
                sawTilde = false
                switch byte {
                case UInt8(ascii: "."): return .detach(out)
                case UInt8(ascii: "~"): out.append(byte)
                default: out += [UInt8(ascii: "~"), byte]
                }
                atLineStart = byte == 0x0D || byte == 0x0A
                continue
            }
            if atLineStart, byte == UInt8(ascii: "~") {
                sawTilde = true
                atLineStart = false
                continue
            }
            out.append(byte)
            atLineStart = byte == 0x0D || byte == 0x0A
        }
        return .send(out)
    }
}
