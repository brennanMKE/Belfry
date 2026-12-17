// InstanceVerbs.swift

import BelfryProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

// MARK: - instances, urls, instance create|remove (issue 0096)

/// One instance as `instances` lists it: its registry entry and what its socket said.
struct InstanceEntry: Encodable {
    enum State: String, Encodable {
        case running
        case stopped
        /// Something is there (a live pid, a listener on its web port, a socket that errs) but its
        /// socket doesn't answer status.
        case unreachable
    }

    var tag: String
    var state: State
    var version: String?
    var pid: Int32?
    var startedAt: Date?
    var uptimeSeconds: Int?
    var ports: BelfryInstance.Ports
    var apiOff: Bool?
    /// The web UI isn't served: the running host says so, or a stopped one on Linux (web off by default).
    var webOff: Bool?
    var localOnly: Bool
    var origin: String?
    var terminals: Int?
    var pairedDevices: Int?
    var keyPinPrefix: String?
    var dataFolder: String
    var socket: String
    var service: String
    var builtIn: Bool
    var configured: Bool
    var note: String?

    private enum CodingKeys: String, CodingKey {
        case tag, state, version, pid, startedAt, uptimeSeconds, ports, apiOff, webOff, localOnly, origin, terminals, pairedDevices
        case keyPinPrefix, dataFolder, socket, service, builtIn, configured, note
    }
}

struct InstanceURLs: Encodable {
    struct Web: Encodable {
        /// `http://localhost:<web port>`, the loopback listener.
        var local: String
        /// `https://<tailnet name>:<tailnet port>`; nil when local only or the name is unknown.
        var tailnet: String?
        var localOnly: Bool
        var tailscaleServe: TailscaleSnapshot.ServeMapping?
        /// What to run when `tailscale serve` doesn't map it.
        var serveCommand: String?
    }

    struct API: Encodable {
        var port: UInt16
        /// `<name>.local:<port>`, where Bonjour exists.
        var local: String?
        /// `<tailnet name>:<port>`.
        var tailnet: String?
        /// Every address a device can add, the recommended first (issue 0107).
        var addresses: [DeviceAddresses.Address]
        var tailscaleNote: String?
    }

    var tag: String
    var state: InstanceEntry.State
    /// Nil when the web UI is off.
    var web: Web?
    /// Nil when the device API is off.
    var api: API?
    var note: String?
}

extension Command {
    func registryFailure(_ error: BelfryInstanceRegistry.Error) -> any Error {
        switch error {
        case .badTag: UsageError(error.description)
        case .notFound: CLIFailure(code: .notFound, message: error.description)
        default: CLIFailure(code: .failed, message: error.description)
        }
    }

    /// What `instance`'s socket says, and what it means.
    func probe(_ instance: BelfryInstance) async -> (InstanceEntry.State, BelfryStatusReport?, String?) {
        let registry = context.registry
        let client = context.connect(instance.socketPath, clientName)
        do {
            let report = try await client.serverStatus()
            if let served = report.instance, served != instance.tag {
                return (.running, report, "its socket answers as instance \(served)")
            }
            return (.running, report, nil)
        } catch let error as LocalTierError {
            guard case .unavailable = error else { return (.unreachable, nil, error.message) }
            if let running = registry.readRunning(instance.tag), running.pid > 1, kill(running.pid, 0) == 0 || errno == EPERM {
                return (.unreachable, nil, "pid \(running.pid) wrote running.json but its socket doesn't answer")
            }
            if context.portListening(instance.ports.web) {
                return (.unreachable, nil,
                        "something listens on 127.0.0.1:\(instance.ports.web) but nothing answers on its socket (a belfry-host from before the local tier?)")
            }
            return (.stopped, nil, nil)
        } catch {
            return (.unreachable, nil, "\(error)")
        }
    }

    func entry(_ instance: BelfryInstance) async -> InstanceEntry {
        let (state, report, note) = await probe(instance)
        var entry = InstanceEntry(tag: instance.tag, state: state, ports: instance.ports, localOnly: instance.localOnly,
                                  origin: instance.origin, dataFolder: instance.dataFolder.path, socket: instance.socketPath,
                                  service: instance.serviceLabel, builtIn: instance.builtIn, configured: instance.configured,
                                  note: note)
        if let report {
            entry.version = report.version
            entry.pid = report.pid
            entry.startedAt = report.startedAt
            entry.uptimeSeconds = report.uptimeSeconds
            if let web = report.ports.web { entry.ports.web = web }
            if let tailnet = report.ports.tailnet { entry.ports.tailnet = tailnet }
            if let api = report.ports.api { entry.ports.api = api } else { entry.apiOff = true }
            if report.ports.web == nil { entry.webOff = true }
            entry.localOnly = report.ports.tailnet == nil
            entry.origin = report.origin ?? entry.origin
            entry.terminals = report.terminals.running
            entry.pairedDevices = report.devices?.count
            entry.keyPinPrefix = report.key?.pinPrefix
        }
        else if context.registry.layout == .linux { entry.webOff = true }
        return entry
    }

    func entries(_ instances: [BelfryInstance]) async -> [InstanceEntry] {
        await withTaskGroup(of: (Int, InstanceEntry).self) { group in
            for (index, instance) in instances.enumerated() {
                group.addTask { (index, await entry(instance)) }
            }
            var found: [(Int, InstanceEntry)] = []
            for await result in group { found.append(result) }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    func instances() async throws -> String {
        try noExtraPositionals(0)
        let entries = await entries(context.registry.all())
        if json { return try BelfryCLI.encode(entries) }
        guard !entries.isEmpty else { return noServers }
        let header = ["TAG", "STATE", "VERSION", "PID", "UP", "PORTS", "TERMINALS", "DEVICES"]
        let rows = entries.map { entry -> [String] in
            let api: String = entry.apiOff == true ? "off" : String(entry.ports.api)
            let ports = "\(entry.ports.tailnet)/\(entry.ports.web)/\(api)"
            let pid: String = entry.pid.map { String($0) } ?? "-"
            let up: String = entry.uptimeSeconds.map { Format.uptime($0) } ?? "-"
            let terminals: String = entry.terminals.map { String($0) } ?? "-"
            let devices: String = entry.pairedDevices.map { String($0) } ?? "-"
            return [entry.tag, entry.state.rawValue, entry.version ?? "-", pid, up, ports, terminals, devices]
        }
        let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
        func line(_ cells: [String]) -> String {
            zip(cells, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  ")
                .trimmingCharacters(in: .whitespaces)
        }
        var lines = [line(header)] + rows.map(line)
        for entry in entries {
            if let note = entry.note { lines.append("\(entry.tag): \(Format.oneLine(note))") }
        }
        lines.append("ports are tailnet/web/api; `\(context.cliName) urls` prints addresses")
        return lines.joined(separator: "\n") + "\n"
    }

    func urls(only tag: String?) async throws -> String {
        try noExtraPositionals(0)
        let registry = context.registry
        let instances: [BelfryInstance]
        if let tag {
            do {
                guard let instance = try registry.instance(tag) else { throw registryFailure(.notFound(tag)) }
                instances = [instance]
            } catch let error as BelfryInstanceRegistry.Error {
                throw registryFailure(error)
            }
        } else {
            instances = registry.all()
        }
        let tailscale = await context.tailscale()
        let tailnetName = tailscale.dnsName
        var results: [InstanceURLs] = []
        for entry in await entries(instances) {
            let ports = entry.ports
            let tailnet: String? = entry.localOnly ? nil
                : (entry.origin.flatMap { $0.hasPrefix("https://") ? $0 : nil }
                   ?? tailnetName.map { "https://\($0)" + (ports.tailnet == 443 ? "" : ":\(ports.tailnet)") })
            let mapping = entry.localOnly ? nil : tailscale.serveMapping(tailnetPort: ports.tailnet, webPort: ports.web)
            let web = InstanceURLs.Web(local: "http://localhost:\(ports.web)", tailnet: tailnet, localOnly: entry.localOnly,
                                       tailscaleServe: mapping,
                                       serveCommand: mapping == .mapped || mapping == nil
                                           ? nil : "tailscale serve --bg --https=\(ports.tailnet) http://127.0.0.1:\(ports.web)")
            var api: InstanceURLs.API?
            if entry.apiOff != true {
                let addresses = await deviceAddresses(port: ports.api, tailscale: tailscale)
                api = InstanceURLs.API(port: ports.api, local: addresses.addresses.first { $0.kind == .bonjour }?.address,
                                       tailnet: addresses.addresses.first { $0.kind == .tailnetName }?.address,
                                       addresses: addresses.addresses, tailscaleNote: addresses.tailscaleNote)
            }
            var note = entry.note
            if entry.webOff != true, !entry.localOnly, tailnetName == nil, tailnet == nil {
                note = [note, "can't read Tailscale status, so no tailnet name"].compactMap { $0 }.joined(separator: "; ")
            }
            results.append(InstanceURLs(tag: entry.tag, state: entry.state, web: entry.webOff == true ? nil : web, api: api,
                                        note: note))
        }
        if json { return try BelfryCLI.encode(tag == nil ? AnyEncodable(results) : AnyEncodable(results[0])) }
        if results.isEmpty { return noServers }
        var lines: [String] = []
        for result in results {
            lines.append("\(result.tag) (\(result.state.rawValue))")
            if let web = result.web {
                lines.append("  web, this machine   \(web.local)")
                if web.localOnly {
                    lines.append("  web, tailnet        local only")
                } else {
                    let serve = switch web.tailscaleServe {
                    case .mapped?: "tailscale serve maps it"
                    case .elsewhere?: "tailscale serve sends port \(entryPort(web)) elsewhere"
                    case .notMapped?: "not mapped by tailscale serve"
                    case .unknown?, nil: "tailscale serve status unknown"
                    }
                    lines.append("  web, tailnet        \(web.tailnet ?? "unknown") (\(serve))")
                    if let command = web.serveCommand { lines.append("    to map it: \(command)") }
                }
            } else {
                lines.append("  web                 off")
            }
            if let api = result.api {
                let listed = DeviceAddresses(port: api.port, addresses: api.addresses, tailscale: api.tailscaleNote == nil,
                                             tailscaleNote: api.tailscaleNote)
                if api.addresses.isEmpty {
                    lines.append("  device API          port \(api.port), no address found")
                } else {
                    lines.append("  device API (add the server in Batty at one of these)")
                    lines += listed.lines(indent: "    ")
                }
                if let reason = api.tailscaleNote { lines.append("    \(Format.oneLine(reason)): no tailnet addresses") }
            } else {
                lines.append("  device API          off")
            }
            if let note = result.note { lines.append("  note: \(Format.oneLine(note))") }
        }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// What `instances` and `urls` say on a machine with no server (issue 0157).
    var noServers: String {
        let hosts = context.remote == nil ? "" : "; `\(context.cliName) hosts` lists the paired hosts this one reaches"
        return "no Belfry server on \(ClientOnly.machine(context)) (no instances in \(context.registry.root.path))\(hosts)\n"
    }

    private func entryPort(_ web: InstanceURLs.Web) -> String {
        web.tailnet.flatMap { URL(string: $0)?.port.map(String.init) } ?? "443"
    }

    func instanceVerb() async throws -> String {
        switch parsed.positionals.first {
        case "create": return try await createInstance()
        case "remove": return try await removeInstance()
        case nil: throw UsageError("instance takes create or remove")
        case let other?: throw UsageError("instance takes create or remove, not \(other)")
        }
    }

    func instanceTag() throws -> String {
        guard parsed.positionals.count >= 2 else { throw UsageError("instance \(parsed.positionals[0]) needs <tag>") }
        try noExtraPositionals(2)
        let tag = parsed.positionals[1]
        guard BelfryInstance.isValidTag(tag) else { throw registryFailure(.badTag(tag)) }
        return tag
    }

    func port(_ flag: String) throws -> UInt16? {
        guard let text = parsed.value(flag) else { return nil }
        guard let port = UInt16(text), port > 0 else { throw UsageError("bad --\(flag) \(text)") }
        return port
    }

    /// `instance create --install` and `instance remove` change what runs at login: not from inside
    /// an agent terminal, and a person says yes on a terminal, or the caller passes `--yes` with
    /// the user's go-ahead.
    func requirePerson(_ action: String, question: String) async throws {
        if let agent = try? await insideAgentTerminal() {
            throw CLIFailure(code: .failed, message: "a process inside agent terminal \(agent.id) can't \(action)")
        }
        guard !parsed.has("yes") else { return }
        guard context.isInteractive() else {
            throw CLIFailure(code: .failed,
                             message: "`\(context.cliName) instance \(parsed.positionals[0])` needs a person: run it in a terminal on this machine, or pass --yes with the user's go-ahead")
        }
        context.write(question + " [y/N] ")
        let answer = await context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
        guard answer == "y" || answer == "yes" else { throw CLIFailure(code: .failed, message: "nothing changed") }
    }

    func createInstance() async throws -> String {
        let tag = try instanceTag()
        let registry = context.registry
        let install = parsed.has("install")
        let overrides = BelfryInstanceRegistry.PortOverrides(tailnet: try port("tailnet-port"), web: try port("port"),
                                                             api: try port("api-port"))
        // `create <tag> --install` on an instance made earlier installs it. On Linux prod and beta
        // have no app to register them, so they install the same way.
        var existing: BelfryInstance?
        if install, let found = try? registry.instance(tag), found.configured || (found.builtIn && registry.layout == .linux) {
            existing = found
        }
        let instance: BelfryInstance
        if let existing {
            instance = existing
        } else {
            do {
                instance = try registry.plan(tag, ports: overrides, localOnly: parsed.has("local-only"),
                                             origin: parsed.value("origin"), now: context.now())
            } catch {
                throw registryFailure(error)
            }
        }
        let host = parsed.value("host-executable").map { ($0 as NSString).expandingTildeInPath } ?? context.hostExecutable
        if install {
            guard host != nil else {
                throw CLIFailure(code: .failed, message: "no belfry-host beside \(context.cliName); pass --host-executable <path>")
            }
            try await requirePerson("install a service", question: "Install and start \(instance.serviceLabel)?")
        }
        let reused = FileManager.default.fileExists(atPath: instance.dataFolder.path)
        if existing == nil {
            do {
                try registry.create(instance)
            } catch {
                throw registryFailure(error)
            }
        }
        let plan = context.services.plan(for: instance, hostExecutable: host ?? context.variant.hostExecutableName)
        var installed = false
        if install {
            do {
                try await context.services.install(plan)
                installed = true
            } catch {
                throw CLIFailure(code: .failed, message: "created \(tag), but installing \(plan.label) failed: \(error)")
            }
        }
        let run = "\(host ?? context.variant.hostExecutableName) --instance \(tag)"
        let addresses = await deviceAddresses(port: instance.ports.api)
        let created = CreatedInstance(instance: instance, service: plan, installed: installed, reusedData: reused,
                                      run: run, tailscaleServe: instance.localOnly ? nil : instance.tailscaleServeCommand,
                                      deviceAddresses: addresses.addresses,
                                      pair: "\(context.cliName) --instance \(tag) pair")
        if json { return try BelfryCLI.encode(created) }
        var lines = [
            (existing == nil ? "created \(tag)" : "\(tag) exists") + (reused ? " (reusing its data folder: same key and pairings)" : ""),
            "  ports      tailnet \(instance.ports.tailnet), web \(instance.ports.web), api \(instance.ports.api)"
                + (instance.localOnly ? " (local only)" : ""),
            "  data       \(instance.dataFolder.path)",
            "  socket     \(instance.socketPath)",
            "  config     \(registry.configURL(tag).path)",
            "  service    \(plan.label)" + (installed ? " (installed and started)" : " (not installed)"),
        ]
        if !plan.file.isEmpty { lines.append("  file       \(plan.file)") }
        if !installed {
            lines.append("run it by hand: \(run)")
            lines.append("or at login (a person, or with the user's go-ahead): \(context.cliName) instance create \(tag) --install")
        }
        if !instance.localOnly { lines.append("share it on the tailnet: \(instance.tailscaleServeCommand)") }
        lines.append("reach it: \(context.cliName) --instance \(tag) diagnostics")
        lines.append("pair a device\(installed ? "" : " once it runs") (a person, in a terminal): \(created.pair)")
        if let first = addresses.recommended {
            lines.append("  in Batty: Settings › Remote Terminals › Add Server…, enter \(first)")
        }
        lines.append("  every address: \(context.cliName) urls --instance \(tag)")
        return lines.joined(separator: "\n") + "\n"
    }

    func removeInstance() async throws -> String {
        let tag = try instanceTag()
        let registry = context.registry
        if BelfryInstance.isBuiltIn(tag) { throw registryFailure(.builtIn(tag)) }
        let instance: BelfryInstance
        do {
            guard let found = try registry.instance(tag), found.configured else { throw BelfryInstanceRegistry.Error.notFound(tag) }
            instance = found
        } catch let error as BelfryInstanceRegistry.Error {
            throw registryFailure(error)
        }
        let deleteData = parsed.has("delete-data")
        try await requirePerson("remove an instance",
                                question: "Stop and remove \(tag)?" + (deleteData ? " Its key, pairings and passkeys are deleted." : ""))
        let unregistered: Bool
        do {
            unregistered = try await context.services.uninstall(instance)
        } catch {
            throw CLIFailure(code: .failed, message: "can't unregister \(instance.serviceLabel): \(error)")
        }
        let target = context.connect(instance.socketPath, BelfryLocalAdmin.client)
        var stoppedPID: Int32?
        if let pid = await ServerControl.answeringPID(target), pid > 1 {
            let result: ServerControl.StopResult
            do {
                result = try await ServerControl.stop(pid: pid, stopper: context.stopper,
                                                      answering: { await ServerControl.answeringPID(target) }, pause: context.sleep)
            } catch {
                throw CLIFailure(code: .failed, message: "can't stop pid \(pid): \(error)")
            }
            guard result == .stopped else {
                throw CLIFailure(code: .failed, message: "\(tag)'s server (pid \(pid)) is still answering; nothing was removed")
            }
            stoppedPID = pid
        }
        do {
            try registry.remove(tag, deleteData: deleteData)
        } catch {
            throw registryFailure(error)
        }
        let removed = RemovedInstance(tag: tag, unregistered: unregistered, stoppedPID: stoppedPID, deletedData: deleteData,
                                      dataFolder: deleteData ? nil : instance.dataFolder.path)
        if json { return try BelfryCLI.encode(removed) }
        var lines = ["removed \(tag)"]
        if unregistered { lines.append("  unregistered \(instance.serviceLabel)") }
        if let stoppedPID { lines.append("  stopped pid \(stoppedPID)") }
        lines.append(deleteData ? "  deleted \(registry.folder(tag).path)"
                     : "  kept \(instance.dataFolder.path) (create \(tag) again to reuse its key and pairings)")
        return lines.joined(separator: "\n") + "\n"
    }
}

struct CreatedInstance: Encodable {
    var instance: BelfryInstance
    var service: InstanceServicePlan
    var installed: Bool
    var reusedData: Bool
    /// The command that runs it by hand.
    var run: String
    var tailscaleServe: String?
    /// Where devices add this server, the recommended first (issue 0107).
    var deviceAddresses: [DeviceAddresses.Address]
    /// The command that opens pairing and shows the PIN.
    var pair: String
}

struct RemovedInstance: Encodable {
    var tag: String
    var unregistered: Bool
    var stoppedPID: Int32?
    var deletedData: Bool
    /// The data folder kept; nil when deleted.
    var dataFolder: String?
}

struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
}
