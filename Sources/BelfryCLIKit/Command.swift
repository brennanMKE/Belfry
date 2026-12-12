// Command.swift

import BelfryProtocol
import Foundation

/// One run of a server verb.
struct Command {
    let parsed: ParsedArguments
    let json: Bool
    let context: CLIContext
    let client: any LocalTierClient
    /// The `BelfryInstance` tag selected: `--instance`, `BELFRY_INSTANCE`, else the build's own.
    var instance: String = BelfryInstance.prod
    var clientName: String = BelfryCLI.defaultClient

    func run(_ verb: String) async throws -> Data {
        verb == "output" ? try await output() : Data(try await runText(verb).utf8)
    }

    func runText(_ verb: String) async throws -> String {
        switch verb {
        case "list": try await list()
        case "info": try await info()
        case "create": try await create()
        case "send": try await send()
        case "wait": try await wait()
        case "attention": try await attention()
        case "status": try await status()
        case "label": try await label()
        case "signal": try await signal()
        case "close": try await simple { try await client.terminate($0) }
        case "forget": try await simple { try await client.forget($0) }
        case "diagnostics": try await diagnostics()
        case "pair": try await pair()
        case "devices": try await devices()
        case "handoff": try await handoff()
        case "web": try await web()
        default: throw UsageError("unknown verb \(verb)")
        }
    }

    // MARK: - Arguments

    /// An explicit id, else `BELFRY_TERMINAL_ID`.
    func terminalID(_ explicit: String?) throws -> String {
        if let explicit { return explicit }
        guard let id = context.environment[BelfryEnvironment.terminalID], !id.isEmpty else {
            throw UsageError("no id: pass one or set BELFRY_TERMINAL_ID")
        }
        return id
    }

    /// Asks for the hand-off, then waits until the same pid answers as a newer image.
    func handoff() async throws -> String {
        try noExtraPositionals(0)
        let limit = try timeout()
        let executable = parsed.value("executable").map { ($0 as NSString).expandingTildeInPath }
        let accepted = try await client.handoff(LocalHandoffRequest(executable: executable))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        while true {
            if let report = try? await client.serverStatus(), (report.handoffs ?? 0) > accepted.handoffs {
                guard report.pid == accepted.pid else {
                    throw CLIFailure(code: .failed, message: "a new server (pid \(report.pid)) answers, not pid \(accepted.pid): its processes ended")
                }
                break
            }
            guard clock.now < deadline else {
                throw CLIFailure(code: .timedOut, message: "the server didn't come back within \(Format.seconds(limit))")
            }
            try await context.sleep(.milliseconds(100))
        }
        if json { return try BelfryCLI.encode(accepted) }
        return "handed off to \(accepted.executable): pid \(accepted.pid) kept, \(accepted.running) running\n"
    }

    func noExtraPositionals(_ allowed: Int) throws {
        if parsed.positionals.count > allowed { throw UsageError("unexpected \(parsed.positionals[allowed])") }
        if parsed.sawSeparator { throw UsageError("unexpected --") }
    }

    func duration(_ flag: String) throws -> Duration? {
        guard let text = parsed.value(flag) else { return nil }
        guard let seconds = Double(text), seconds > 0, seconds.isFinite else {
            throw UsageError("--\(flag) needs a positive number of seconds")
        }
        return .milliseconds(Int64(seconds * 1000))
    }

    func labels(_ pairs: [String], flag: String) throws -> [String: String] {
        var labels: [String: String] = [:]
        for pair in pairs {
            guard let parsed = TerminalLabels.parse(pair) else {
                throw UsageError("\(flag) needs key=value with a key of [a-z0-9._-]: \(pair)")
            }
            labels[parsed.key] = parsed.value
        }
        return labels
    }

    /// The secret for `scope`: `--secret-file`, else the env. For the status scope the control
    /// secret also works, so it is the fallback. Never from argv.
    func secret(_ scope: SecretScope) throws -> String? {
        if let path = parsed.value("secret-file") {
            let data: Data
            do { data = try context.readFile(path) } catch { throw CLIFailure(code: .failed, message: "can't read \(path)") }
            if let both = try? BelfryJSON.decoder().decode(ProcessSecrets.self, from: data) {
                return both.secret(scope).value
            }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw CLIFailure(code: .failed, message: "\(path) is empty") }
            return text
        }
        let env = context.environment
        switch scope {
        case .control: return env[BelfryEnvironment.controlSecret]
        case .status: return env[BelfryEnvironment.statusSecret] ?? env[BelfryEnvironment.controlSecret]
        }
    }

    func timeout() throws -> Duration {
        try duration("timeout") ?? BelfryCLI.defaultTimeout
    }

    // MARK: - Verbs

    func list() async throws -> String {
        try noExtraPositionals(0)
        let filter = try labels(parsed.all("label"), flag: "--label")
        let kind = try parsed.value("kind").map { name in
            guard let kind = TerminalKind(rawValue: name) else { throw UsageError("--kind is terminal or pipe") }
            return kind
        }
        let creator = parsed.value("creator")
        let terminals = try await client.terminals(labels: filter).filter { terminal in
            TerminalLabels.matches(terminal.labels, filter)
                && (kind == nil || terminal.kind == kind)
                && (creator == nil || Format.creatorName(terminal.creator) == creator)
        }
        if json { return try BelfryCLI.encode(terminals) }
        guard !terminals.isEmpty else { return "" }
        let now = context.now()
        let rows = [["ID", "STATE", "KIND", "CREATOR", "ATTENTION", "IDLE", "TITLE", "LABELS"]]
            + terminals.map { Format.row($0, now: now) }
        return rows.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n"
    }

    func fetch(_ id: String) async throws -> TerminalInfo {
        guard let terminal = try await client.terminals(labels: [:]).first(where: { $0.id == id }) else {
            throw LocalTierError.notFound(id)
        }
        return terminal
    }

    func info() async throws -> String {
        try noExtraPositionals(1)
        let terminal = try await fetch(try terminalID(parsed.positionals.first))
        return json ? try BelfryCLI.encode(terminal) : Format.details(terminal)
    }

    func create() async throws -> String {
        if let extra = parsed.positionals.first { throw UsageError("unexpected \(extra); argv goes after --") }
        guard !parsed.rest.isEmpty else { throw UsageError("create needs -- argv...") }
        var environment: [String: String] = [:]
        if parsed.has("env-inherit") {
            environment = context.environment
            for name in [BelfryEnvironment.terminalID, BelfryEnvironment.statusSecret, BelfryEnvironment.controlSecret] {
                environment[name] = nil
            }
        }
        for pair in parsed.all("env") {
            guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
                throw UsageError("--env needs K=V: \(pair)")
            }
            environment[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
        }
        let policy: ControllerPolicy
        switch parsed.value("controller") ?? "any" {
        case "any": policy = .any
        case "creator-only", "creatorOnly": policy = .creatorOnly
        default: throw UsageError("--controller is any or creator-only")
        }
        guard let kind = TerminalKind(rawValue: parsed.value("kind") ?? "terminal") else {
            throw UsageError("--kind is terminal or pipe")
        }
        var exports: [SecretScope] = [.status]
        if parsed.has("export-secret") {
            exports = try parsed.all("export-secret").map { name in
                guard let scope = SecretScope(rawValue: name) else { throw UsageError("--export-secret is status or control") }
                return scope
            }
        }
        let request = LocalCreateRequest(arguments: parsed.rest, environment: environment,
                                         workingDirectory: parsed.value("cwd"),
                                         displayName: parsed.value("display") ?? parsed.rest[0],
                                         labels: try labels(parsed.all("label"), flag: "--label"),
                                         kind: kind, controllerPolicy: policy, exportSecrets: exports)
        if let problem = request.problem { throw UsageError(problem) }
        let created = try await client.create(request)
        if let path = parsed.value("secrets-file") {
            do {
                try context.writePrivateFile(path, try BelfryJSON.encoder().encode(created.secrets))
            } catch {
                throw CLIFailure(code: .failed, message: "created \(created.id) but couldn't write \(path); close it and retry")
            }
        }
        return json ? try BelfryCLI.encode(created.terminal) : created.id + "\n"
    }

    /// Recent output through the output route: never attaches, so it works on exited processes
    /// and demotes no one. `--raw` writes the buffer's bytes unaltered.
    func output() async throws -> Data {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        func count(_ flag: String) throws -> Int? {
            try parsed.value(flag).map { text in
                guard let count = Int(text), count > 0 else { throw UsageError("--\(flag) needs a positive number") }
                return count
            }
        }
        let request = TerminalOutputRequest(lines: try count("lines"), bytes: try count("bytes"),
                                            format: parsed.has("raw") ? .raw : .text)
        if request.lines != nil && request.bytes != nil { throw UsageError("--lines and --bytes can't both be given") }
        if parsed.has("raw") && json { throw UsageError("--raw writes bytes; leave out --json") }
        switch try await client.output(id, request) {
        case .raw(let raw):
            return raw.bytes
        case .text(let output):
            if json { return Data(try BelfryCLI.encode(output).utf8) }
            let text = output.text
            return Data((text.isEmpty || text.hasSuffix("\n") ? text : text + "\n").utf8)
        }
    }

    func send() async throws -> String {
        let id: String
        var text: String
        let positionals = parsed.positionals + parsed.rest
        if parsed.has("stdin") {
            guard positionals.count <= 1 else { throw UsageError("--stdin takes no text") }
            id = try terminalID(positionals.first)
            text = String(decoding: context.readStandardInput(), as: UTF8.self)
        } else {
            switch positionals.count {
            case 1: id = try terminalID(nil); text = positionals[0]
            case 2: id = positionals[0]; text = positionals[1]
            case 0: throw UsageError("send needs <text> or --stdin")
            default: throw UsageError("send takes [id] <text>; quote the text")
            }
        }
        if parsed.has("enter") { text += "\r" }
        let bytes = Data(text.utf8)
        let limit = try timeout()
        let stream = try await client.attach(id, role: .controller, secret: try secret(.control))
        let seq: UInt64 = 1
        let outcome = try await Waiter(stream: stream, sleep: context.sleep, timeout: limit, quiet: nil).run(
            start: { try await stream.send(.sequencedInput(seq: seq, bytes)) },
            decide: { event in
                switch event {
                case .frame(.inputAck(seq)): return .done(.acked)
                case .frame(.role(.observer)): return .done(.failed("another controller took over before the input was written"))
                case .frame(.exited): return .done(.failed("the process exited before the input was written"))
                case .frame(.error(let message)): return .done(.failed(message))
                default: return .keepWaiting
                }
            })
        switch outcome {
        case .acked:
            return json ? try BelfryCLI.encode(SendResult(id: id, bytes: bytes.count)) : ""
        case .failed(let message):
            throw CLIFailure(code: .failed, message: message)
        default:
            throw CLIFailure(code: .failed, message: "unexpected wait result")
        }
    }

    func wait() async throws -> String {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        let conditions = ["exit", "attention", "match", "quiet"].filter(parsed.has)
        guard conditions.count == 1 else { throw UsageError("wait needs one of --exit, --attention, --match, --quiet") }
        let regex = try parsed.value("match").map { pattern in
            do { return try NSRegularExpression(pattern: pattern) } catch { throw UsageError("--match: invalid regex") }
        }
        let quiet = try duration("quiet")
        let limit = try timeout()

        let current = try await fetch(id)
        if parsed.has("exit"), case .exited(let code) = current.state { return try report(.exited(code), id: id) }
        if parsed.has("attention"), current.attention.level != .none { return try report(.attention(current.attention), id: id) }

        let stream: any LocalTierStream
        do {
            stream = try await client.attach(id, role: .observer, secret: nil)
        } catch LocalTierError.refused(let why) {
            // It may have exited between the check above and the attach.
            if parsed.has("exit"), case .exited(let code) = try await fetch(id).state { return try report(.exited(code), id: id) }
            throw LocalTierError.refused(why)
        }
        var live = false
        var recent = ""
        let outcome = try await Waiter(stream: stream, sleep: context.sleep, timeout: limit, quiet: quiet).run(
            start: {},
            decide: { event in
                switch event {
                case .frame(.replayEnd):
                    live = true
                    return .armQuiet
                case .frame(.exited(let code, _)):
                    return .done(parsed.has("exit") ? .exited(code) : .failed("the process exited"))
                case .frame(.status(let report)) where parsed.has("attention") && report.attention.level != .none:
                    return .done(.attention(report.attention))
                case .frame(.output(let bytes)) where live:
                    if let regex {
                        recent = String((recent + ANSI.strip(String(decoding: bytes, as: UTF8.self))).suffix(64 * 1024))
                        let range = NSRange(recent.startIndex..., in: recent)
                        if let match = regex.firstMatch(in: recent, range: range), let found = Range(match.range, in: recent) {
                            return .done(.matched(String(recent[found])))
                        }
                    }
                    return .armQuiet
                case .quiet:
                    return .done(.quiet)
                case .ended:
                    return .done(.failed("the stream ended"))
                default:
                    return .keepWaiting
                }
            })
        return try report(outcome, id: id)
    }

    private func report(_ outcome: WaitOutcome, id: String) throws -> String {
        switch outcome {
        case .exited(let code):
            return json ? try BelfryCLI.encode(WaitResult(id: id, event: "exit", code: code)) : "exited \(code)\n"
        case .attention(let attention):
            if json { return try BelfryCLI.encode(WaitResult(id: id, event: "attention", attention: attention)) }
            return "attention \(Format.attention(attention))\n"
        case .matched(let text):
            return json ? try BelfryCLI.encode(WaitResult(id: id, event: "match", text: text)) : "matched \(Format.oneLine(text))\n"
        case .quiet:
            return json ? try BelfryCLI.encode(WaitResult(id: id, event: "quiet")) : "quiet\n"
        case .failed(let message):
            throw CLIFailure(code: .failed, message: message)
        case .acked:
            throw CLIFailure(code: .failed, message: "unexpected wait result")
        }
    }

    func attention() async throws -> String {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        guard let name = parsed.value("level") else { throw UsageError("attention needs --level none|question|approval|review") }
        guard let level = AttentionLevel(rawValue: name) else { throw UsageError("--level is none, question, approval or review") }
        let attention = TerminalAttention(level: level, reason: parsed.value("reason"))
        if let problem = attention.problem { throw UsageError(problem) }
        try await client.setAttention(id, attention, secret: try secret(.status))
        return json ? try BelfryCLI.encode(attention) : ""
    }

    /// The host's status report (`GET /v1/local/status`).
    func diagnostics() async throws -> String {
        try noExtraPositionals(0)
        let report = try await client.serverStatus()
        return json ? try BelfryCLI.encode(report) : Format.report(report)
    }

    func status() async throws -> String {
        try noExtraPositionals(1)
        let ownID = context.environment[BelfryEnvironment.terminalID].flatMap { $0.isEmpty ? nil : $0 }
        if parsed.positionals.isEmpty, ownID == nil, !parsed.has("set"), !parsed.has("clear"), !parsed.has("schema") {
            return try await diagnostics()
        }
        let id = try terminalID(parsed.positionals.first)
        if parsed.has("clear") {
            guard !parsed.has("set"), !parsed.has("schema") else { throw UsageError("--clear takes no --set or --schema") }
            try await client.setStatus(id, nil, secret: try secret(.status))
            return json ? "null\n" : ""
        }
        guard let source = parsed.value("set") else {
            guard !parsed.has("schema") else { throw UsageError("--schema needs --set") }
            let current = try await fetch(id).status
            if json { return try current.map { try BelfryCLI.encode($0) } ?? "null\n" }
            return current.map { "\($0.schema)\n\($0.body)\n" } ?? ""
        }
        guard let schema = parsed.value("schema") else { throw UsageError("--set needs --schema <name>") }
        let body: Data
        if source == "-" {
            body = context.readStandardInput()
        } else {
            do { body = try context.readFile(source) } catch { throw CLIFailure(code: .failed, message: "can't read \(source)") }
        }
        let status = TerminalStatus(schema: schema, body: String(decoding: body, as: UTF8.self))
        if let problem = status.problem { throw UsageError(problem) }
        try await client.setStatus(id, status, secret: try secret(.status))
        return json ? try BelfryCLI.encode(status) : ""
    }

    func label() async throws -> String {
        if parsed.sawSeparator { throw UsageError("unexpected --") }
        var positionals = parsed.positionals
        let explicit = positionals.first.flatMap { $0.contains("=") ? nil : $0 }
        if explicit != nil { positionals.removeFirst() }
        let id = try terminalID(explicit)
        let set = try labels(positionals, flag: "label")
        let remove = parsed.all("remove")
        guard !set.isEmpty || !remove.isEmpty else { throw UsageError("label needs k=v or --remove k") }
        let labels = try await client.updateLabels(id, LocalLabelsRequest(set: set, remove: remove), secret: try secret(.control))
        if json { return try BelfryCLI.encode(LocalLabelsResponse(labels: labels)) }
        return labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined()
    }

    func signal() async throws -> String {
        try noExtraPositionals(2)
        let positionals = parsed.positionals
        guard let name = positionals.last else { throw UsageError("signal needs a signal name, e.g. INT") }
        let id = try terminalID(positionals.count == 2 ? positionals[0] : nil)
        guard let number = Signals.number(name) else { throw UsageError("unknown signal \(name)") }
        try await client.signal(id, number, secret: try secret(.control))
        return json ? try BelfryCLI.encode(SignalResult(id: id, signal: number)) : ""
    }

    func simple(_ action: (String) async throws -> Void) async throws -> String {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        try await action(id)
        return json ? try BelfryCLI.encode(["id": id]) : ""
    }
}

// MARK: - Pairing and devices

extension Command {
    /// Whether this run changes pairing or devices, which needs a person at a terminal and the
    /// admin client.
    static func needsPerson(_ verb: String, _ parsed: ParsedArguments) -> Bool {
        switch verb {
        case "pair", "web": true
        case "devices":
            switch parsed.positionals.first {
            case "unpair": true
            case "permissions": parsed.positionals.count > 2
            default: false
            }
        default: false
        }
    }

    static func isPermissionEdit(_ argument: String) -> Bool {
        guard argument.count > 1, let sign = argument.first, sign == "+" || sign == "-", argument != "-h" else { return false }
        return argument.dropFirst().allSatisfy { $0.isLetter }
    }

    func pair() async throws -> String {
        let positionals = parsed.positionals
        switch positionals.first {
        case nil:
            if json { throw UsageError("pair talks with you; use `pair open`, `pair list --json` and `pair confirm` to script") }
            try await converse(seconds: try windowSeconds())
            return ""
        case "open":
            try noExtraPositionals(1)
            let state = try await client.openPairing(seconds: try windowSeconds())
            return json ? try BelfryCLI.encode(state) : Self.describe(state)
        case "list":
            try noExtraPositionals(1)
            let state = try await client.pairingState(waitingUnlessChangedFrom: nil)
            return json ? try BelfryCLI.encode(state) : Self.describe(state)
        case "confirm", "reject":
            guard positionals.count == 2 else { throw UsageError("pair \(positionals[0]) needs a request id from `pair list`") }
            let id = positionals[1]
            if positionals[0] == "reject" {
                try await client.rejectPairing(id)
                return json ? try BelfryCLI.encode(["id": id]) : "rejected\n"
            }
            let result = try await client.confirmPairing(id)
            if json { return try BelfryCLI.encode(result) }
            return result.paired.map { "paired \(Format.oneLine($0.name)) (\($0.keyHash.prefix(16))…)\n" }
                ?? "confirmed; waiting for the other device to confirm too\n"
        case "close":
            try noExtraPositionals(1)
            try await client.closePairing()
            return json ? "{}\n" : ""
        case let other?:
            throw UsageError("pair takes open, list, confirm, reject or close, not \(other)")
        }
    }

    func windowSeconds() throws -> Int? {
        try parsed.value("for").map { text in
            guard let seconds = Int(text), BelfryLocalAdmin.windowSeconds.contains(seconds) else {
                throw UsageError("--for is 10 to 600 seconds")
            }
            return seconds
        }
    }

    /// `pair` with no subcommand: opens the window, shows the PIN when a device pairs by PIN (a
    /// new one when it replaces it), asks about each code request as it comes, and ends when a
    /// device has paired or the window closes.
    func converse(seconds: Int?) async throws {
        let write = context.write
        var state = try await client.openPairing(seconds: seconds)
        let until = state.expiresAt.map { $0.formatted(date: .omitted, time: .standard) } ?? "?"
        write("pairing open until \(until): start pairing on the other device; Ctrl-C to stop\n")
        var asked: Set<String> = []
        var confirmed: [LocalPairingRequest] = []
        var shownPIN: LocalPINPairing?
        var pinDevices: [String: String] = [:]
        while state.open {
            if state.pin != shownPIN {
                write(Self.describePINChange(from: shownPIN, to: state.pin))
                shownPIN = state.pin
                if let pin = state.pin { pinDevices[pin.keyHash] = pin.deviceName }
            }
            for request in state.requests where !asked.contains(request.id) {
                asked.insert(request.id)
                write("\"\(Format.oneLine(request.deviceName))\" (\(request.keyHash.prefix(16))…) shows code \(request.code).\n")
                write("Does the other device show \(request.code) too? [y/N] ")
                guard let line = await context.readLine() else {
                    try? await client.rejectPairing(request.id)
                    try? await client.closePairing()
                    write("\nno answer; rejected it and closed the window\n")
                    return
                }
                let answer = line.trimmingCharacters(in: .whitespaces).lowercased()
                if answer == "y" || answer == "yes" {
                    let result = try await client.confirmPairing(request.id)
                    if let device = result.paired {
                        write("paired \"\(Format.oneLine(device.name))\"\n")
                        return
                    }
                    confirmed.append(request)
                    write("confirmed; waiting for the other device to confirm too\n")
                } else {
                    try await client.rejectPairing(request.id)
                    write("rejected\n")
                }
            }
            let current = try await client.pairingState(waitingUnlessChangedFrom: nil)
            if current.pin != shownPIN {
                state = current
                continue
            }
            state = try await client.pairingState(waitingUnlessChangedFrom: current.waitKnown)
        }
        let devices = try await client.devices()
        if let paired = confirmed.first(where: { request in devices.contains { $0.keyHash == request.keyHash } }) {
            write("paired \"\(Format.oneLine(paired.deviceName))\"\n")
        } else if let name = pinDevices.first(where: { entry in devices.contains { $0.keyHash == entry.key } })?.value {
            write("paired \"\(Format.oneLine(name))\"\n")
        } else {
            write("pairing window closed\n")
        }
    }

    /// What `pair` writes when the PIN pairing changes: who asks and the PIN, large; a new PIN;
    /// tries left; or the device giving up. Never logged.
    static func describePINChange(from old: LocalPINPairing?, to new: LocalPINPairing?) -> String {
        guard let new else {
            return old.map { "\"\(Format.oneLine($0.deviceName))\" stopped pairing\n" } ?? ""
        }
        let tries = "\(new.triesLeft) \(new.triesLeft == 1 ? "try" : "tries")"
        if let old, old.id == new.id, old.pin == new.pin {
            return "wrong PIN on \"\(Format.oneLine(new.deviceName))\": \(tries) left\n"
        }
        let heading = if let old, old.id == new.id {
            "Too many wrong tries. New PIN for \"\(Format.oneLine(new.deviceName))\":"
        } else {
            "\"\(Format.oneLine(new.deviceName))\" (\(new.keyHash.prefix(16))…) wants to pair. Type this PIN on it:"
        }
        return "\(heading)\n\n" + Format.bigDigits(new.pin).map { "    " + $0 }.joined(separator: "\n")
            + "\n\n    PIN \(new.pin.map(String.init).joined(separator: " ")) (\(tries)\(new.pinsLeft > 0 ? "" : ", last PIN"))\n\n"
    }

    static func describe(_ state: LocalPairingState) -> String {
        guard state.open else { return "pairing closed\n" }
        let until = state.expiresAt.map { $0.formatted(date: .omitted, time: .standard) } ?? "?"
        guard !state.requests.isEmpty || state.pin != nil else { return "pairing open until \(until), no requests yet\n" }
        var text = "pairing open until \(until)\n"
        if let pin = state.pin {
            text += "\"\(Format.oneLine(pin.deviceName))\" (\(pin.keyHash.prefix(16))…) pairs by PIN \(pin.pin), "
                + "\(pin.triesLeft) \(pin.triesLeft == 1 ? "try" : "tries") left\n"
        }
        guard !state.requests.isEmpty else { return text }
        let rows = [["ID", "DEVICE", "PIN", "CODE"]] + state.requests.map {
            [$0.id, Format.oneLine($0.deviceName), String($0.keyHash.prefix(16)), $0.code]
        }
        return text + rows.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n"
    }

    func devices() async throws -> String {
        let positionals = parsed.positionals
        switch positionals.first {
        case nil, "list":
            try noExtraPositionals(1)
            let devices = try await client.devices()
            if json { return try BelfryCLI.encode(devices) }
            guard !devices.isEmpty else { return "" }
            let rows = [["PIN", "NAME", "PERMISSIONS", "PAIRED", "LAST SEEN"]] + devices.map(Self.row)
            return rows.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n"
        case "permissions":
            guard positionals.count >= 2 else { throw UsageError("devices permissions needs a pin from `devices`") }
            let device = try await resolve(positionals[1])
            var names = device.permissions
            for edit in positionals.dropFirst(2) {
                guard Self.isPermissionEdit(edit) else { throw UsageError("permissions are +name or -name: \(edit)") }
                let name = String(edit.dropFirst())
                if edit.hasPrefix("+") {
                    if !names.contains(name) { names.append(name) }
                } else {
                    names.removeAll { $0 == name }
                }
            }
            let result = positionals.count > 2 ? try await client.setDevicePermissions(device.keyHash, names) : device
            return json ? try BelfryCLI.encode(result) : (result.permissions.isEmpty ? "none" : result.permissions.joined(separator: " ")) + "\n"
        case "unpair":
            guard positionals.count == 2 else { throw UsageError("devices unpair needs a pin from `devices`") }
            let device = try await resolve(positionals[1])
            try await client.unpairDevice(device.keyHash)
            return json ? try BelfryCLI.encode(device) : "unpaired \(Format.oneLine(device.name))\n"
        case let other?:
            throw UsageError("devices takes list, permissions or unpair, not \(other)")
        }
    }

    /// The one paired device whose key pin starts with `prefix` (4 or more hex digits).
    func resolve(_ prefix: String) async throws -> LocalDevice {
        let prefix = prefix.lowercased()
        guard prefix.count >= 4, prefix.allSatisfy(\.isHexDigit) else {
            throw UsageError("a pin is 4 or more hex digits from `devices`: \(prefix)")
        }
        let matches = try await client.devices().filter { $0.keyHash.hasPrefix(prefix) }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw CLIFailure(code: .notFound, message: "no paired device \(prefix)")
        default: throw UsageError("\(prefix) matches \(matches.count) devices; give more of the pin")
        }
    }

    static func row(_ device: LocalDevice) -> [String] {
        [String(device.keyHash.prefix(16)), Format.oneLine(device.name),
         device.permissions.isEmpty ? "none" : device.permissions.joined(separator: ","),
         device.pairedAt.formatted(.iso8601), device.lastConnectedAt?.formatted(.iso8601) ?? "-"]
    }
}

struct SendResult: Encodable {
    var id: String
    var bytes: Int
}

struct SignalResult: Encodable {
    var id: String
    var signal: Int32
}

struct WaitResult: Encodable {
    var id: String
    var event: String
    var code: Int32?
    var attention: TerminalAttention?
    var text: String?
}

enum Signals {
    static let names: [String: Int32] = [
        "HUP": 1, "INT": 2, "QUIT": 3, "KILL": 9, "USR1": 30, "USR2": 31, "TERM": 15,
        "STOP": 17, "TSTP": 18, "CONT": 19, "WINCH": 28,
    ]

    static func number(_ text: String) -> Int32? {
        if let number = Int32(text) { return (1...31).contains(number) ? number : nil }
        var name = text.uppercased()
        if name.hasPrefix("SIG") { name.removeFirst(3) }
        return names[name]
    }
}
