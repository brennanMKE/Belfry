// Remote.swift

import BelfryIdentity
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

    /// This Mac's shared client store (issue 0146), which the CLIs and Batty all use. The first
    /// time, it takes the key and hosts of the CLI's own folder from 0143
    /// (`<Application Support>/<bundle id>.cli`), so nothing pairs again.
    public static func store(variant: BelfryVariant, environment: [String: String]) -> BelfryClientStore {
        let store = BelfryClientStore.standard(environment: environment)
        if environment["BELFRY_CLIENT_HOME"] == nil, environment["BELFRY_CLI_HOME"] == nil {
            for legacyVariant in [variant] + BelfryVariant.allCases.filter({ $0 != variant }) {
                let legacy = BelfryClientStore.applicationSupportFolder
                    .appendingPathComponent(legacyVariant.bundleIdentifier + ".cli", isDirectory: true)
                let hosts = (try? BelfryClientStore(folder: legacy).hosts()) ?? PairedHosts()
                if (try? store.adopt(keyFile: legacy.appendingPathComponent("device.key"), hosts: hosts)) == true { break }
            }
        }
        return store
    }
}

extension PairedHosts {
    /// `name`, else the default host, else the only one.
    public func resolve(_ name: String?, cli: String) throws -> PairedHost {
        if let name {
            guard let host = host(named: name) else {
                throw CLIFailure(code: .notFound, message: "no paired host \(name); `\(cli) hosts` lists them")
            }
            return host
        }
        if let host = preferred { return host }
        if hosts.isEmpty { throw CLIFailure(code: .failed, message: "no paired hosts; pair one with `\(cli) hosts pair <address>`") }
        throw UsageError("which host? pass --host, or set one with `\(cli) hosts default <name>`")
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
