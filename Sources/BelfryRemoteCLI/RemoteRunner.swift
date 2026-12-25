// RemoteRunner.swift

#if os(macOS)
import BelfryClient
import BelfryCLIKit
import BelfryIdentity
import BelfryProtocol
import Foundation

/// The `belfry` verbs that reach another machine's server as a paired device (issue 0143).
public struct RemoteRunner: RemoteVerbRunner {
    public init() {}

    public func run(_ verb: String, _ parsed: ParsedArguments, json: Bool, context: CLIContext) async throws -> Data {
        let remote = Remote(parsed: parsed, json: json, context: context)
        switch verb {
        case "hosts": return Data(try await remote.hosts().utf8)
        case "list": return Data(try await remote.list().utf8)
        case "attach": return Data(try await remote.attach().utf8)
        case "control": return Data(try await remote.open(role: .controller).utf8)
        case "observe": return Data(try await remote.open(role: .observer).utf8)
        default: throw UsageError("unknown verb \(verb)")
        }
    }

    public func data(_ request: DataVerbRequest, target: DataTarget, context: CLIContext) async throws {
        try await DataStream(request: request, target: target, context: context).run()
    }
}

struct Remote {
    let parsed: ParsedArguments
    let json: Bool
    let context: CLIContext

    var cli: String { context.cliName }
    var store: BelfryClientStore { RemoteVerbs.store(variant: context.variant, environment: context.environment) }

    // MARK: - hosts

    func hosts() async throws -> String {
        var positionals = parsed.positionals
        let action = positionals.isEmpty ? "list" : positionals.removeFirst()
        let store = self.store
        let hosts = try store.hosts()
        switch action {
        case "list":
            guard positionals.isEmpty else { throw UsageError("unexpected \(positionals[0])") }
            if json { return try encode(hosts) }
            guard !hosts.hosts.isEmpty else {
                return "no hosts paired yet; run `\(cli) pair` on the host, then `\(cli) hosts pair <host>:<port>` here\n"
            }
            let rows = [["NAME", "ADDRESS", "KEY", "PAIRED", "DEFAULT"]] + hosts.hosts.map { host in
                [host.name, host.url.absoluteString, String(host.keyHash.prefix(8)),
                 ISO8601DateFormatter().string(from: host.pairedAt), host.name == hosts.defaultHost ? "yes" : ""]
            }
            return rows.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n"
        case "pair":
            guard positionals.count == 1 else { throw UsageError("hosts pair needs <address>") }
            return try await pair(positionals[0], store: store)
        case "default":
            guard positionals.count == 1 else { throw UsageError("hosts default needs <name>") }
            let host = try hosts.resolve(positionals[0], cli: cli)
            let updated = try store.updateHosts { hosts in
                hosts.defaultHost = host.name
                return hosts
            }
            return json ? try encode(updated) : ""
        case "remove":
            guard positionals.count == 1 else { throw UsageError("hosts remove needs <name>") }
            let host = try hosts.resolve(positionals[0], cli: cli)
            let updated = try store.updateHosts { hosts in
                hosts.remove(host.name)
                return hosts
            }
            if json { return try encode(updated) }
            let defaultNote = host.name == hosts.defaultHost
                ? updated.defaultHost.map { "; \($0) is now the default" } ?? "; no host is the default now"
                : ""
            return "removed \(host.name)\(defaultNote); unpair this machine there with `\(cli) devices unpair` too\n"
        default:
            throw UsageError("hosts takes list, pair, default or remove")
        }
    }

    private func pair(_ address: String, store: BelfryClientStore) async throws -> String {
        let given = parsed.value("pin")
        guard given != nil || context.isInteractive() else {
            throw CLIFailure(code: .failed, message: "`\(cli) hosts pair` needs a person: run it in a terminal (or pass --pin)")
        }
        if let name = parsed.value("name"), !Self.isValidName(name) {
            throw UsageError("--name needs 1 to 64 bytes of [A-Za-z0-9._-]")
        }
        let expectedKey = try parsed.value("key-pin").map { text in
            let hex = text.lowercased()
            guard hex.utf8.count == 64, hex.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
                throw UsageError("--key-pin needs the server's whole key pin: 64 hex digits")
            }
            return hex
        }
        var code: String?
        if let given {
            code = given == "-" ? await context.readLine()?.trimmingCharacters(in: .whitespaces) : given
            guard let code, Self.isPIN(code) else { throw UsageError("--pin needs a PIN: four digits") }
        }
        let url = try HostAddress.url(address, defaultPort: context.variant.apiPort)
        let identity = try identity()
        let pairing: BelfryPINPairing
        do {
            pairing = try await BelfryPINPairing.start(baseURL: url, identity: identity, deviceName: deviceName)
        } catch BelfryPINPairingError.notOpen {
            throw CLIFailure(code: .failed, message: "pairing isn't open on \(url.host ?? address): run `\(cli) pair` there first")
        } catch BelfryPINPairingError.notOffered {
            throw CLIFailure(code: .failed, message: "\(url.host ?? address) doesn't pair by PIN; update its Belfry")
        } catch let error as BelfryPINPairingError {
            throw CLIFailure(code: .failed, message: "can't pair: \(error)")
        } catch {
            throw CLIFailure(code: .failed, message: "can't reach \(url.absoluteString): \(error.localizedDescription)")
        }
        if let expectedKey, pairing.serverPin.hex.lowercased() != expectedKey {
            await pairing.cancel()
            throw CLIFailure(code: .failed, message: "\(url.host ?? address)'s key pin is \(pairing.serverPin.hex.prefix(8))…, not the --key-pin given; not paired")
        }
        var paired: PairedDevice?
        if let code {
            do {
                paired = try await pairing.submit(pin: code)
            } catch let error as BelfryPINPairingError {
                await pairing.cancel()
                switch error {
                case .wrongPIN, .newPIN: throw CLIFailure(code: .failed, message: "wrong PIN; not paired")
                default: throw CLIFailure(code: .failed, message: "pairing failed: \(error)")
                }
            }
        } else {
            context.write("Pairing with \(pairing.serverName) (key \(pairing.serverPin.hex.prefix(8))).\n")
        }
        while paired == nil {
            context.write("Type the 4-digit PIN it shows: ")
            guard let line = await context.readLine() else {
                await pairing.cancel()
                throw CLIFailure(code: .failed, message: "no PIN; pairing cancelled")
            }
            do {
                paired = try await pairing.submit(pin: line.trimmingCharacters(in: .whitespaces))
            } catch BelfryPINPairingError.wrongPIN(let left) {
                context.write("Wrong PIN, \(left) \(left == 1 ? "try" : "tries") left.\n")
            } catch BelfryPINPairingError.newPIN {
                context.write("Wrong PIN; it shows a new one now.\n")
            } catch BelfryPINPairingError.http(400, "invalidPIN") {
                context.write("A PIN is four digits.\n")
            } catch let error as BelfryPINPairingError {
                throw CLIFailure(code: .failed, message: "pairing failed: \(error)")
            }
        }
        let name = parsed.value("name") ?? Self.hostName(from: pairing.serverName)
        let host = PairedHost(name: name, url: url, keyHash: pairing.serverPin.hex, pairedAt: Date())
        let stored = try store.updateHosts { $0.upsert(host) }
        if json { return try encode(stored) }
        return "Paired with \(pairing.serverName) as \(stored.name). Try `\(cli) list --host \(stored.name)`.\n"
    }

    static func isPIN(_ text: String) -> Bool {
        text.utf8.count == 4 && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// A host name from a server's display name: `yoyo` from "yoyo", `Brennans-Mac-mini` from
    /// "Brennan's Mac mini".
    static func hostName(from serverName: String) -> String {
        let mapped = serverName.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
                ? Character(scalar) : "-"
        }
        let collapsed = String(mapped).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return collapsed.isEmpty ? "host" : String(collapsed.prefix(64))
    }

    static func isValidName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count)
            && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    // MARK: - list, attach, control, observe

    func list() async throws -> String {
        try noExtraPositionals(0)
        let (host, client) = try connect()
        var terminals = try await call(host) { try await client.terminals() }
        if parsed.has("detached") {
            terminals = terminals.filter { $0.state == .running && $0.controller == nil }
        }
        if json { return try encode(terminals) }
        return TerminalSelector.table(terminals, now: context.now())
    }

    func attach() async throws -> String {
        guard parsed.has("new") else { throw UsageError("attach needs --new; to reattach use `\(cli) control <number>`") }
        try noExtraPositionals(0)
        try requirePerson()
        let (host, client) = try connect()
        let size = TerminalIO.windowSize() ?? TerminalGrid(columns: 80, rows: 24)
        let command = parsed.rest.isEmpty ? nil : parsed.rest.map(Self.shellQuoted).joined(separator: " ")
        let tags = parsed.all("tag")
        if let bad = tags.first(where: { !TerminalTags.isValid($0) }) { throw UsageError("--tag: not a tag: \(bad)") }
        let request = CreateTerminalRequest(workingDirectory: parsed.value("cwd"), command: command,
                                            columns: Int(size.columns), rows: Int(size.rows),
                                            pixelWidth: Int(size.pixelWidth), pixelHeight: Int(size.pixelHeight),
                                            exportSecrets: [.status, .control], client: BelfryCLI.defaultClient,
                                            tags: tags, description: parsed.value("description"))
        let created = try await call(host) { try await client.create(request) }
        return try await TerminalSession(client: client, host: host, terminal: created.terminal, role: .controller,
                                         ifUncontrolled: true, cli: cli).run()
    }

    func open(role: TerminalRole) async throws -> String {
        try noExtraPositionals(1)
        guard let selector = parsed.positionals.first else { throw UsageError("which terminal? pass its number or id") }
        try requirePerson()
        let (host, client) = try connect()
        let terminals = try await call(host) { try await client.terminals() }
        let terminal = try TerminalSelector.find(selector, in: terminals, host: host.name)
        guard terminal.state == .running else {
            throw CLIFailure(code: .failed, message: "terminal \(selector) on \(host.name) has exited")
        }
        // The server lets this device take its own control back without asking, but another of
        // this Mac's windows is someone else to a person: only --take takes it.
        if role == .controller, !parsed.has("take"), let controller = terminal.controller {
            let name = terminal.number.map(String.init) ?? terminal.id
            throw CLIFailure(code: .failed, message: "\(host.name) #\(name) is controlled by \(controller): `\(cli) control \(name) --take` takes it, `\(cli) observe \(name)` watches")
        }
        return try await TerminalSession(client: client, host: host, terminal: terminal, role: role,
                                         ifUncontrolled: !parsed.has("take"), cli: cli).run()
    }

    // MARK: - Helpers

    private func requirePerson() throws {
        guard context.isInteractive() else {
            throw CLIFailure(code: .failed, message: "this needs a person: run it in a terminal (stdin and stdout a terminal)")
        }
    }

    private func noExtraPositionals(_ allowed: Int) throws {
        if parsed.positionals.count > allowed { throw UsageError("unexpected \(parsed.positionals[allowed])") }
    }

    /// The Mac's name: every client here shares this identity, so the host's device list shows the
    /// Mac, not the app.
    private var deviceName: String {
        context.localHostName() ?? ProcessInfo.processInfo.hostName
    }

    private func identity() throws -> DeviceIdentity {
        do {
            return try store.identity(name: deviceName)
        } catch {
            throw CLIFailure(code: .failed, message: "can't load this Mac's client key: \(error)")
        }
    }

    private func connect() throws -> (PairedHost, BelfryClient) {
        let host = try store.hosts().resolve(parsed.value("host"), cli: cli)
        return (host, BelfryClient(baseURL: host.url, serverPin: KeyPin(hex: host.keyHash), identity: try identity()))
    }

    /// Runs a request, turning transport and refusal errors into one line naming the host.
    private func call<T>(_ host: PairedHost, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as BelfryClientError {
            switch error {
            case .http(403, _, _), .http(401, _, _):
                throw CLIFailure(code: .failed, message: "\(host.name) refused this device; is it still paired there?")
            case .http(404, let message, _):
                throw CLIFailure(code: .notFound, message: "\(host.name): \(message)")
            case .limit(let refusal):
                throw CLIFailure(code: .failed, message: "\(host.name): \(refusal)")
            default:
                throw CLIFailure(code: .failed, message: "\(host.name): \(error)")
            }
        } catch is BelfryDeviceRefused {
            throw CLIFailure(code: .failed, message: "\(host.name) at \(host.url.absoluteString) refused this device in the TLS handshake, "
                + "most likely because it doesn't know it; pair this device with it again (`\(cli) hosts pair`)")
        } catch let error as URLError {
            throw CLIFailure(code: .failed, message: "can't reach \(host.name) at \(host.url.absoluteString): \(error.localizedDescription)")
        }
    }

    private func encode(_ value: some Encodable) throws -> String {
        String(decoding: try BelfryJSON.encoder().encode(value), as: UTF8.self) + "\n"
    }

    static func shellQuoted(_ word: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%_+=:,./-")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(safe.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
#endif
