// ClientOnly.swift

import BelfryIdentity
import BelfryProtocol
import Foundation

/// A machine with no Belfry server, only paired hosts (issue 0157): a laptop that reaches its
/// Mac minis and Raspberry Pis. Verbs that need this machine's server say so instead of failing on
/// its socket, and `list` lists the default paired host's terminals.
enum ClientOnly {
    /// The verbs that manage this machine's server.
    static let serverVerbs: Set<String> = ["diagnostics", "pair", "devices", "limits", "prompts", "handoff", "server", "web",
                                           "documents", "project"]
    /// The verbs that act on this machine's server's processes.
    static let processVerbs: Set<String> = ["info", "create", "output", "send", "wait", "attention", "open", "request", "status",
                                            "label",
                                            "tag", "describe", "signal", "disconnect", "close", "forget"]
    /// The verbs that reach paired hosts, listed first on a machine without a server.
    static let clientVerbs = ["hosts", "list", "attach", "control", "observe", "data"]

    /// Whether this run would talk to this machine's server, through the default socket.
    static func needsLocalServer(_ verb: String) -> Bool {
        verb == "list" || serverVerbs.contains(verb) || processVerbs.contains(verb)
    }

    /// Whether a server is set up here: something at the default socket, or any instance in the
    /// registry (prod's or beta's data folder, a configured instance, a running alpha or gamma).
    /// Reads files only; never connects, starts or creates anything.
    static func localServerExists(registry: BelfryInstanceRegistry, defaultSocket: String) -> Bool {
        FileManager.default.fileExists(atPath: defaultSocket) || !registry.all().isEmpty
    }

    static func machine(_ context: CLIContext) -> String {
        context.registry.layout == .macOS ? "this Mac" : "this machine"
    }

    /// Why `verb` did nothing here, and what reaches other machines instead.
    static func refusal(_ verb: String, parsed: ParsedArguments, context: CLIContext) -> CLIFailure {
        let cli = context.cliName
        let manages = serverVerbs.contains(verb) || (verb == "status" && parsed.positionals.isEmpty)
        let what = manages ? "manages a server here" : "works on the processes of a server here"
        let elsewhere = context.remote == nil
            ? "this \(cli) can't reach other machines (that needs macOS)"
            : "to reach other machines use `\(cli) hosts`, then `\(cli) list`, `\(cli) control <number>` or `\(cli) observe <number>`"
        return CLIFailure(code: .failed, message: "There is no Belfry server on \(machine(context)). `\(cli) \(verb)` \(what); \(elsewhere).")
    }

    /// `list` with no server here: the default paired host's terminals, else how to pick one.
    static func listDefaultHost(_ parsed: ParsedArguments, json: Bool, context: CLIContext) async throws -> Data {
        guard let remote = context.remote else { throw refusal("list", parsed: parsed, context: context) }
        let cli = context.cliName
        let hosts: PairedHosts
        do {
            hosts = try RemoteVerbs.store(variant: context.variant, environment: context.environment).hosts()
        } catch {
            throw CLIFailure(code: .failed, message: "can't read the paired hosts: \(error)")
        }
        guard !hosts.hosts.isEmpty else {
            throw CLIFailure(code: .failed, message: "There is no Belfry server on \(machine(context)) and no paired host: run `\(cli) pair` on a host, then `\(cli) hosts pair <address>` here")
        }
        guard let host = hosts.preferred else {
            throw UsageError("There is no Belfry server on \(machine(context)), so `\(cli) list` lists a paired host's terminals: pass --host <name>, or set one with `\(cli) hosts default <name>`")
        }
        var parsed = parsed
        parsed.values["host"] = [host.name]
        return try await remote.run("list", parsed, json: json, context: context)
    }
}
