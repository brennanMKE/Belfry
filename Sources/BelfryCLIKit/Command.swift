// Command.swift

import BelfryProtocol
import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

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
        case "open": try await openLink()
        case "request": try await clientRequest()
        case "status": try await status()
        case "label": try await label()
        case "tag": try await tag()
        case "describe": try await describe()
        case "signal": try await signal()
        case "disconnect": try await disconnect()
        case "close": try await simple { try await client.terminate($0) }
        case "forget": try await simple { try await client.forget($0) }
        case "diagnostics": try await diagnostics()
        case "pair": try await pair()
        case "devices": try await devices()
        case "limits": try await limits()
        case "prompts": try await prompts()
        case "handoff": try await handoff()
        case "web": try await web()
        case "documents": try await documents()
        case "project": try await project()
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
            if let report = try? await client.serverStatus() {
                // A new pid: the new image ended before it served. With hand-off keepers (0.4.1 and
                // later, issue 0237) the next start took the terminals back; without, they ended.
                guard report.pid == accepted.pid else {
                    throw CLIFailure(code: .failed, message: "the new image (pid \(accepted.pid)) ended before it served and a new server "
                                     + "(pid \(report.pid)) answers: terminals its hand-off keeper held were taken back by it "
                                     + "(builds before 0.4.1 have no keeper: theirs ended); see `list`")
                }
                if (report.handoffs ?? 0) > accepted.handoffs { break }
            }
            guard clock.now < deadline else {
                throw CLIFailure(code: .timedOut, message: "the server didn't come back within \(Format.seconds(limit)); if it hangs, "
                                 + "restart it: its hand-off keeper (0.4.1 and later) holds the terminals for the next start")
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

    func tags(_ names: [String], flag: String) throws -> [String] {
        if let bad = names.first(where: { !TerminalTags.isValid($0) }) {
            throw UsageError("\(flag) needs 1 to \(TerminalTags.maxBytes) bytes of [a-z0-9._-]: \(bad)")
        }
        return names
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
        case .unknown: return nil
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
        let parent = parsed.value("parent")
        let terminalFilter = TerminalFilter(labels: filter, tags: try tags(parsed.all("tag"), flag: "--tag"),
                                            client: parsed.value("client"))
        let terminals = try await client.terminals(terminalFilter).filter { terminal in
            terminalFilter.matches(terminal)
                && (kind == nil || terminal.kind == kind)
                && (creator == nil || Format.creatorName(terminal.creator) == creator)
                && (parent == nil || terminal.parent == parent)
        }
        if json { return try BelfryCLI.encode(terminals) }
        guard !terminals.isEmpty else { return "" }
        let now = context.now()
        let rows = [["ID", "STATE", "KIND", "CREATOR", "CLIENT", "ATTENTION", "IDLE", "TITLE", "DESCRIPTION", "LABELS", "TAGS"]]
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
        var requests: ClientRequestState?
        do {
            requests = try await client.clientRequestState(terminal.id)
        } catch LocalTierError.unsupported, LocalTierError.notFound {}
        if json { return try BelfryCLI.encode(TerminalDetails(terminal: terminal, clientRequests: requests)) }
        return Format.details(terminal) + (requests.map(Format.clientRequests) ?? "")
    }

    func create() async throws -> String {
        if let extra = parsed.positionals.first { throw UsageError("unexpected \(extra); argv goes after --") }
        guard !parsed.rest.isEmpty else { throw UsageError("create needs -- argv...") }
        let asParent = parsed.has("as-parent")
        if asParent, context.environment[BelfryEnvironment.terminalID]?.isEmpty ?? true {
            throw UsageError("--as-parent acts for the terminal it runs in: BELFRY_TERMINAL_ID isn't set")
        }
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
        let repeated = parsed.value("request-id")
        if let repeated, !CreateRequestID.isValid(repeated) {
            throw UsageError("--request-id is 1 to \(CreateRequestID.maxBytes) printable ASCII characters without spaces")
        }
        let requestID = repeated ?? UUID().uuidString.lowercased()
        let request = LocalCreateRequest(arguments: parsed.rest, environment: environment,
                                         workingDirectory: parsed.value("cwd"),
                                         displayName: parsed.value("display") ?? parsed.rest[0],
                                         labels: try labels(parsed.all("label"), flag: "--label"),
                                         kind: kind, controllerPolicy: policy, exportSecrets: exports,
                                         tags: try tags(parsed.all("tag"), flag: "--tag"),
                                         terminalDescription: parsed.value("description"), requestID: requestID)
        if let problem = request.problem { throw UsageError(problem) }
        if repeated != nil, !(try await client.serverInfo()).offers(ServerCapability.terminalsCreateOnce) {
            throw CLIFailure(code: .failed, message: "this host's Belfry can't repeat a create safely (it lacks \(ServerCapability.terminalsCreateOnce)); check `\(context.cliName) list` before creating again")
        }
        do {
            return try await create(request, asParent: asParent)
        } catch LocalTierError.unavailable(let why) {
            throw LocalTierError.unavailable("\(why); if the terminal may have started, `\(context.cliName) create --request-id \(requestID) ...` with the same arguments repeats this create without starting a second one")
        }
    }

    private func create(_ request: LocalCreateRequest, asParent: Bool) async throws -> String {
        let created: CreatedTerminal
        if asParent {
            guard let secret = try secret(.status), !secret.isEmpty else {
                throw UsageError("--as-parent needs this terminal's BELFRY_STATUS_SECRET or BELFRY_CONTROL_SECRET")
            }
            do {
                created = try await client.createAsParent(request, secret: secret)
            } catch LocalTierError.unsupported {
                throw CLIFailure(code: .failed, message: "this host's Belfry can't create terminals as the parent's device (it lacks \(ServerCapability.localCreateAsParent)); update it")
            }
        } else {
            created = try await client.create(request)
        }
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
        let controlSecret = try secret(.control)
        let stream: any LocalTierStream
        do {
            stream = parsed.has("if-uncontrolled")
                ? try await client.attachIfUncontrolled(id, secret: controlSecret)
                : try await client.attach(id, role: .controller, secret: controlSecret)
        } catch let refusal as LocalTierControlled {
            var result = SendResult(id: id, bytes: 0, controlled: true)
            // Read after the refusal, so whoever has control now, if anyone still does.
            if json { result.controlledBy = try? await client.terminals(labels: [:]).first { $0.id == id }?.controlledBy }
            throw CLIFailure(code: .controlled, message: "\(refusal.message); nothing was typed",
                             stdout: json ? try BelfryCLI.encode(result) : "")
        }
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

    /// At most this many terminals in one `wait` (issue 0209): each is one observer stream.
    static let maxWaitTerminals = 64

    /// One id waits as before. Several ids, or a `--label`/`--tag` filter resolved once at the
    /// start, wait concurrently: the first to meet the condition wins (or, with `--all`, every one
    /// must), and the answer names it.
    func wait() async throws -> String {
        if parsed.sawSeparator { throw UsageError("unexpected --") }
        let conditions = ["exit", "attention", "match", "quiet"].filter(parsed.has)
        guard conditions.count == 1 else { throw UsageError("wait needs one of --exit, --attention, --match, --quiet") }
        let pattern = parsed.value("match")
        if let pattern, (try? NSRegularExpression(pattern: pattern)) == nil { throw UsageError("--match: invalid regex") }
        let quiet = try duration("quiet")
        let limit = try timeout()
        let filter = TerminalFilter(labels: try labels(parsed.all("label"), flag: "--label"),
                                    tags: try tags(parsed.all("tag"), flag: "--tag"))
        let max = Self.maxWaitTerminals
        var ids: [String]
        if !filter.isEmpty {
            guard parsed.positionals.isEmpty else { throw UsageError("give ids or --label/--tag, not both") }
            let exit = parsed.has("exit")
            ids = try await client.terminals(filter).filter { exit || $0.state == .running }.map(\.id)
            guard !ids.isEmpty else {
                let what = filter.queryItems.map { "--\($0.name) \($0.value)" }.joined(separator: " ")
                throw CLIFailure(code: .notFound, message: "no \(exit ? "" : "running ")terminal matches \(what)")
            }
            guard ids.count <= max else { throw UsageError("\(ids.count) terminals match; wait takes at most \(max)") }
        } else {
            ids = []
            for id in parsed.positionals where !ids.contains(id) { ids.append(id) }
            guard ids.count <= max else { throw UsageError("wait takes at most \(max) ids") }
            if ids.isEmpty { ids = [try terminalID(nil)] }
        }
        let all = parsed.has("all")
        if ids.count == 1 && filter.isEmpty && !all {
            return try line(try await waitOne(ids[0], pattern: pattern, quiet: quiet, limit: limit), id: ids[0], named: false)
        }

        let fired = try await withThrowingTaskGroup(of: (Int, WaitOutcome).self) { group in
            for (index, id) in ids.enumerated() {
                group.addTask { (index, try await waitNaming(id, pattern: pattern, quiet: quiet, limit: limit)) }
            }
            defer { group.cancelAll() }
            var outcomes = [WaitOutcome?](repeating: nil, count: ids.count)
            while let (index, outcome) = try await group.next() {
                if !all { return [(ids[index], outcome)] }
                outcomes[index] = outcome
            }
            return zip(ids, outcomes).compactMap { id, outcome in outcome.map { (id, $0) } }
        }
        if json {
            let results = fired.map { waitResult($0.1, id: $0.0) }
            return try all ? BelfryCLI.encode(results) : BelfryCLI.encode(results[0])
        }
        return try fired.map { try line($0.1, id: $0.0, named: true) }.joined()
    }

    /// `waitOne`, with a failure that would end a wait on several terminals saying which one.
    private func waitNaming(_ id: String, pattern: String?, quiet: Duration?, limit: Duration) async throws -> WaitOutcome {
        do {
            let outcome = try await waitOne(id, pattern: pattern, quiet: quiet, limit: limit)
            if case .failed(let message) = outcome { throw CLIFailure(code: .failed, message: "\(id): \(message)") }
            return outcome
        } catch LocalTierError.refused(let why) {
            throw CLIFailure(code: .failed, message: "\(id): \(why)")
        } catch LocalTierError.failed(let why) {
            throw CLIFailure(code: .failed, message: "\(id): \(why)")
        }
    }

    private func waitOne(_ id: String, pattern: String?, quiet: Duration?, limit: Duration) async throws -> WaitOutcome {
        let regex = try pattern.map { try NSRegularExpression(pattern: $0) }
        let current = try await fetch(id)
        if parsed.has("exit"), case .exited(let code) = current.state { return .exited(code) }
        if parsed.has("attention"), current.attention.level != .none { return .attention(current.attention) }

        let stream: any LocalTierStream
        do {
            stream = try await client.attach(id, role: .observer, secret: nil)
        } catch LocalTierError.refused(let why) {
            // It may have exited between the check above and the attach.
            if parsed.has("exit"), case .exited(let code) = try await fetch(id).state { return .exited(code) }
            throw LocalTierError.refused(why)
        }
        var live = false
        var recent = ""
        return try await Waiter(stream: stream, sleep: context.sleep, timeout: limit, quiet: quiet).run(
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
    }

    private func waitResult(_ outcome: WaitOutcome, id: String) -> WaitResult {
        switch outcome {
        case .exited(let code): WaitResult(id: id, event: "exit", code: code)
        case .attention(let attention): WaitResult(id: id, event: "attention", attention: attention)
        case .matched(let text): WaitResult(id: id, event: "match", text: text)
        case .quiet, .acked, .failed: WaitResult(id: id, event: "quiet")
        }
    }

    /// One wait's answer: the event alone for one id, as always; after the id when there are several.
    private func line(_ outcome: WaitOutcome, id: String, named: Bool) throws -> String {
        let text: String
        switch outcome {
        case .exited(let code): text = "exited \(code)"
        case .attention(let attention): text = "attention \(Format.attention(attention))"
        case .matched(let match): text = "matched \(Format.oneLine(match))"
        case .quiet: text = "quiet"
        case .failed(let message): throw CLIFailure(code: .failed, message: message)
        case .acked: throw CLIFailure(code: .failed, message: "unexpected wait result")
        }
        if json && !named { return try BelfryCLI.encode(waitResult(outcome, id: id)) }
        return (named ? id + " " : "") + text + "\n"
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

    /// Whether `argument` is an http or https link, as `$BROWSER <url>` passes one.
    static func looksLikeLink(_ argument: String) -> Bool {
        let lower = argument.prefix(8).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    /// Asks the client in control of this terminal to open a link (issue 0168). Exit 0 only when
    /// it opened; every other answer exits 1 so the caller can open it here instead.
    func openLink() async throws -> String {
        guard let url = parsed.positionals.first else { throw UsageError("open needs <url>") }
        try noExtraPositionals(1)
        if let problem = OpenLink.problem(with: url) { throw UsageError(problem) }
        guard let id = context.environment[BelfryEnvironment.terminalID], !id.isEmpty else {
            throw UsageError("open acts for the terminal it runs in: BELFRY_TERMINAL_ID isn't set")
        }
        let response: OpenLinkResponse
        do {
            response = try await client.openLink(id, url: url, secret: try secret(.status))
        } catch LocalTierError.unsupported {
            let response = OpenLinkResponse(answer: .unsupported)
            throw CLIFailure(code: .failed, message: "this host's Belfry can't ask the client to open links (it lacks \(ClientRequestToken.open)); update it",
                             stdout: json ? try BelfryCLI.encode(response) : "")
        }
        let output = json ? try BelfryCLI.encode(response) : ""
        let message: String
        switch response.answer {
        case .opened: return output
        case .declined: message = "the client declined to open the link"
        case .noClient: message = "no client controls this terminal; open the link here instead"
        case .unsupported:
            message = "\(response.client.map { DisplayText.oneLine($0) } ?? "the client") can't open links (it lacks \(response.token)); update it, or open the link here"
        case .noAnswer: message = "the client didn't answer; open the link here instead"
        case .received, .done, .pending, .unknown:
            message = "the client answered \(DisplayText.oneLine(response.answer.rawValue))"
        }
        throw CLIFailure(code: .failed, message: message, stdout: output)
    }

    /// Sends standard input to the client in control of this terminal as a request of `kind`
    /// (issue 0187) and prints the client's answer. Exit 0 only for `done`.
    func clientRequest() async throws -> String {
        guard let kind = parsed.positionals.first else { throw UsageError("request needs <kind>, such as batty/1") }
        try noExtraPositionals(1)
        if let problem = ClientKindRequests.kindProblem(kind) { throw UsageError(problem) }
        var wait: Int?
        if let text = parsed.value("wait") {
            guard let seconds = Int(text), (1...ClientKindRequests.maxWaitSeconds).contains(seconds) else {
                throw UsageError("--wait needs 1 to \(ClientKindRequests.maxWaitSeconds) seconds")
            }
            wait = seconds
        }
        guard let id = context.environment[BelfryEnvironment.terminalID], !id.isEmpty else {
            throw UsageError("request acts for the terminal it runs in: BELFRY_TERMINAL_ID isn't set")
        }
        let input = context.readStandardInput()
        guard !input.isEmpty else { throw UsageError("request reads its body on stdin, and stdin is empty") }
        guard input.count <= ClientKindRequests.maxBodyBytes else {
            throw UsageError("the body is longer than \(ClientKindRequests.maxBodyBytes) bytes")
        }
        guard let body = String(validating: input, as: UTF8.self) else { throw UsageError("the body isn't UTF-8") }
        let response: ClientKindResponse
        do {
            response = try await client.clientRequest(id, ClientKindRequest(kind: kind, body: body, wait: wait), secret: try secret(.status))
        } catch LocalTierError.unsupported {
            throw CLIFailure(code: .failed, message: "this host's Belfry can't pass requests to the client (it lacks \(ServerCapability.clientRequests)); update it",
                             stdout: json ? try BelfryCLI.encode(ClientKindResponse(answer: .unsupported, kind: kind)) : "")
        }
        if json {
            let output = try BelfryCLI.encode(response)
            if response.answer == .done { return output }
            throw CLIFailure(code: .failed, message: Self.requestProblem(response), stdout: output)
        }
        guard response.answer == .done else { throw CLIFailure(code: .failed, message: Self.requestProblem(response)) }
        return response.body ?? ""
    }

    /// Why a client request didn't end `done`, as one line.
    static func requestProblem(_ response: ClientKindResponse) -> String {
        switch response.answer {
        case .noClient: "no client controls this terminal"
        case .unsupported:
            "\(response.app.map { DisplayText.oneLine($0) } ?? "the client") can't take \(response.kind) requests; update it"
        case .noAnswer: "the client didn't take the request; nothing was done, so it is safe to try again"
        case .pending:
            response.reason == .detached
                ? "the client took the request, then went away; it may have been done: check before trying again"
                : "the client took the request but didn't answer in time; it may have been done: check before trying again"
        case .declined: "the client declined"
        default: "the client answered \(DisplayText.oneLine(response.answer.rawValue))"
        }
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
            guard let current else {
                throw CLINotice(message: "no status set for terminal \(id); `\(context.cliName) diagnostics` shows the server")
            }
            return "\(Format.oneLine(current.schema))\n\(Format.lines(current.body))\n"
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
        return labels.sorted { $0.key < $1.key }.map { "\($0.key)=\(Format.oneLine($0.value))\n" }.joined()
    }

    /// Any local client may tag; a creator-only process needs the control secret, sent when set.
    func tag() async throws -> String {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        let add = try tags(parsed.all("add"), flag: "--add")
        let remove = try tags(parsed.all("remove"), flag: "--remove")
        let tags: [String]
        if add.isEmpty && remove.isEmpty {
            tags = try await fetch(id).tags
        } else {
            tags = try await client.updateTags(id, TerminalTagsRequest(add: add, remove: remove), secret: try secret(.control))
        }
        if json { return try BelfryCLI.encode(TerminalTagsResponse(tags: tags)) }
        return tags.map { $0 + "\n" }.joined()
    }

    /// The same rules as `tag`; `--set` or `--clear` changes it, neither shows it.
    func describe() async throws -> String {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        let text = parsed.value("set")
        if text != nil && parsed.has("clear") { throw UsageError("describe takes --set or --clear, not both") }
        if let text, let problem = TerminalDescription.problem(with: text) { throw UsageError("--set: \(problem)") }
        let description: String?
        if text != nil || parsed.has("clear") {
            description = try await client.updateDescription(id, to: text, secret: try secret(.control))
        } else {
            description = try await fetch(id).description
        }
        if json { return try BelfryCLI.encode(TerminalDescriptionResponse(description: description)) }
        return description.map { $0 + "\n" } ?? ""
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

    /// Ends the controller's stream; inside a Belfry terminal with no id, its own (issue 0143).
    func disconnect() async throws -> String {
        try noExtraPositionals(1)
        let id = try terminalID(parsed.positionals.first)
        try await client.releaseControl(id, secret: try secret(.control))
        return json ? try BelfryCLI.encode(["id": id]) : ""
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
        case "limits": parsed.positionals.first == "per-device"
        case "prompts": ["on", "off"].contains(parsed.positionals.first)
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
            if json { throw UsageError("pair shows the PIN as it changes; use `pair open`, `pair list --json` and `pair close` to script") }
            try await converse(seconds: try windowSeconds())
            return ""
        case "open":
            try noExtraPositionals(1)
            let state = try await client.openPairing(seconds: try windowSeconds())
            let addresses = await pairingAddresses(report: try? await client.serverStatus())
            if json { return try BelfryCLI.encode(PairingOpened(state: state, addresses: addresses)) }
            guard let addresses, let first = addresses.recommended else { return Self.describe(state) }
            return Self.describe(state) + "add this server on the other device at:\n" + addresses.lines().joined(separator: "\n")
                + "\nIn Batty: Settings › Remote Terminals › Add Server…, enter \(first)\n"
        case "list":
            try noExtraPositionals(1)
            let state = try await client.pairingState(waitingUnlessChangedFrom: nil)
            return json ? try BelfryCLI.encode(state) : Self.describe(state)
        case "close":
            try noExtraPositionals(1)
            try await client.closePairing()
            return json ? "{}\n" : ""
        case let other?:
            throw UsageError("pair takes open, list or close, not \(other)")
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

    /// `pair` with no subcommand: says the server runs and that this only opens its pairing window,
    /// opens it, says where to add the server (issue 0107), shows the PIN when a device pairs by PIN
    /// (a new one when it replaces it), and ends when a device has paired, the window closes or
    /// Ctrl-C closes it. Refuses, opening nothing, when the server isn't running.
    func converse(seconds: Int?) async throws {
        let write = context.write
        let linux = context.registry.layout == .linux
        let windowSeconds = seconds ?? Self.defaultPairingSeconds
        let report: BelfryStatusReport?
        do {
            report = try await client.serverStatus()
        } catch let error as LocalTierError {
            guard case .unavailable = error else { throw error }
            throw CLIFailure(code: .failed, message: Self.notRunningMessage(
                instance: instance, host: context.localHostName() ?? "this machine", linux: linux, cli: context.cliName))
        }
        var service: String?
        if let report {
            let label = linux ? BelfryInstance.systemdUnit(instance) : BelfryInstance.launchAgentLabel(instance)
            if let pid = await context.launchd.job(label: label).pid, pid == report.pid { service = label }
        }
        write(Self.pairingIntro(instance: instance, host: report?.name ?? context.localHostName() ?? "this machine",
                                linux: linux, service: service, pid: report?.pid, uptimeSeconds: report?.uptimeSeconds,
                                windowSeconds: windowSeconds))
        var state = try await client.openPairing(seconds: seconds)
        let interrupted = Mutex(false)
        let client = self.client
        let interrupts = context.interrupts()
        let watcher = Task {
            for await _ in interrupts {
                interrupted.withLock { $0 = true }
                try? await client.closePairing()
                break
            }
        }
        defer { watcher.cancel() }
        let until = state.expiresAt.map { $0.formatted(date: .omitted, time: .shortened) } ?? "?"
        write(DeviceAddresses.pairingHeader(await pairingAddresses(report: report), until: until, urlsCommand: urlsCommand))
        var shownPIN: LocalPINPairing?
        var pinDevices: [String: String] = [:]
        while state.open, !interrupted.withLock({ $0 }) {
            if state.pin != shownPIN {
                write(Self.describePINChange(from: shownPIN, to: state.pin))
                shownPIN = state.pin
                if let pin = state.pin { pinDevices[pin.keyHash] = pin.deviceName }
            }
            let current = try await client.pairingState(waitingUnlessChangedFrom: nil)
            if current.pin != shownPIN {
                state = current
                continue
            }
            state = try await client.pairingState(waitingUnlessChangedFrom: current.waitKnown)
        }
        let devices = try await client.devices()
        let paired = pinDevices.first(where: { entry in devices.contains { $0.keyHash == entry.key } })?.value
        let expired = state.expiresAt.map { context.now() >= $0 } ?? false
        let ending: PairingEnding = if let paired { .paired(paired) } else if interrupted.withLock({ $0 }) { .interrupted }
            else if expired { .expired } else { .closed }
        write(Self.describeEnding(ending, windowSeconds: windowSeconds))
    }

    enum PairingEnding: Equatable {
        case paired(String)
        case expired
        /// Closed by someone else (Belfry.app, `pair close`).
        case closed
        /// Ctrl-C here.
        case interrupted
    }

    static func describeEnding(_ ending: PairingEnding, windowSeconds: Int) -> String {
        switch ending {
        case .paired(let name): "Paired \"\(Format.oneLine(name))\". Pairing is closed; the server keeps running.\n"
        case .expired: "Pairing window closed (\(DeviceAddresses.windowLength(seconds: windowSeconds)) passed); the server keeps running. Run this again to pair.\n"
        case .closed: "Pairing window closed; the server keeps running. Run this again to pair.\n"
        case .interrupted: "\nPairing window closed; the server keeps running.\n"
        }
    }

    /// The first thing `pair` says: the server already runs, this doesn't start it, and nothing
    /// here stops it.
    static func pairingIntro(instance: String, host: String, linux: Bool, service: String?, pid: Int32?, uptimeSeconds: Int?,
                             windowSeconds: Int) -> String {
        var how: [String] = []
        if let service {
            how.append(linux ? "systemd unit \(service.replacingOccurrences(of: ".service", with: ""))" : "LaunchAgent \(service)")
        } else if let pid {
            how.append("pid \(pid)")
        }
        if let uptimeSeconds { how.append("up \(Format.uptime(uptimeSeconds))") }
        return "Belfry \(instance) is running on \(host)" + (how.isEmpty ? "" : " (\(how.joined(separator: ", ")))")
            + ". This opens a \(DeviceAddresses.windowAdjective(seconds: windowSeconds)) pairing window on it;"
            + " the server keeps running whatever happens here.\n\n"
    }

    /// Why `pair` opened nothing, and the exact command that starts the server.
    static func notRunningMessage(instance: String, host: String, linux: Bool, cli: String) -> String {
        let start = linux ? "systemctl --user start belfry-host@\(instance)" : "\(cli) --instance \(instance) server start"
        return "Belfry \(instance) isn't running on \(host), so nothing can pair with it; this command doesn't start it. Start it with: \(start)"
    }

    static let defaultPairingSeconds = 120

    var urlsCommand: String { "\(context.cliName) urls --instance \(instance)" }

    /// Where devices reach this machine's API on `port`. Never fails: without Tailscale or
    /// interfaces the list is shorter, and says why.
    func deviceAddresses(port: UInt16, tailscale: TailscaleSnapshot? = nil) async -> DeviceAddresses {
        let snapshot: TailscaleSnapshot
        if let tailscale { snapshot = tailscale } else { snapshot = await context.tailscale() }
        let (tailnet, note) = DeviceAddresses.tailnet(fromStatusJSON: snapshot.status)
        return DeviceAddresses.make(port: port, tailnet: tailnet, tailscaleNote: note, interfaces: context.interfaceAddresses(),
                                    bonjourName: context.hasBonjour ? context.localHostName() : nil)
    }

    /// The addresses for the server `pair` talks to: its API port from its status, else the
    /// instance's configured one. Nil when its device API is off.
    func pairingAddresses(report: BelfryStatusReport?) async -> DeviceAddresses? {
        let port: UInt16
        if let report {
            guard let api = report.ports.api else { return nil }
            port = api
        } else if let configured = (try? context.registry.instance(instance))??.ports.api {
            port = configured
        } else {
            port = context.variant.apiPort
        }
        return await deviceAddresses(port: port)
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
        guard let pin = state.pin else { return "pairing open until \(until), no device yet\n" }
        return "pairing open until \(until)\n"
            + "\"\(Format.oneLine(pin.deviceName))\" (\(pin.keyHash.prefix(16))…) pairs by PIN \(pin.pin), "
            + "\(pin.triesLeft) \(pin.triesLeft == 1 ? "try" : "tries") left\n"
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

    /// `limits` (issue 0171): show the terminal limits, or change running terminals per device.
    func limits() async throws -> String {
        let positionals = parsed.positionals
        let limits: LocalTerminalLimits
        switch positionals.first {
        case nil, "show":
            try noExtraPositionals(1)
            limits = try await client.terminalLimits()
        case "per-device":
            guard positionals.count == 2 else { throw UsageError("limits per-device needs a number or default") }
            let value: Int
            if positionals[1] == "default" {
                value = try await client.terminalLimits().activePerCreatorDefault
            } else if let number = Int(positionals[1]) {
                value = number
            } else {
                throw UsageError("limits per-device takes a whole number or default, not \(positionals[1])")
            }
            limits = try await client.setTerminalLimits(LocalTerminalLimitsRequest(activePerCreator: value))
        case let other?:
            throw UsageError("limits takes show or per-device, not \(other)")
        }
        return json ? try BelfryCLI.encode(limits) : Format.limits(limits)
    }

    /// `prompts` (issue 0278): show whether clients are told about permission prompts, or change it.
    func prompts() async throws -> String {
        try noExtraPositionals(1)
        let alerts: LocalPromptAlerts
        switch parsed.positionals.first {
        case nil, "show": alerts = try await client.promptAlerts()
        case "on": alerts = try await client.setPromptAlerts(LocalPromptAlertsRequest(enabled: true))
        case "off": alerts = try await client.setPromptAlerts(LocalPromptAlertsRequest(enabled: false))
        case let other?: throw UsageError("prompts takes show, on or off, not \(other)")
        }
        return json ? try BelfryCLI.encode(alerts) : "permission prompt alerts: \(PromptAlertText.state(alerts))\n"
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

/// `pair open --json`: the pairing state, plus where devices reach the server (absent when its
/// device API is off).
struct PairingOpened: Encodable {
    var state: LocalPairingState
    var addresses: DeviceAddresses?

    private enum CodingKeys: String, CodingKey { case addresses }

    func encode(to encoder: any Encoder) throws {
        try state.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(addresses, forKey: .addresses)
    }
}

struct SendResult: Encodable {
    var id: String
    var bytes: Int
    /// `--if-uncontrolled` typed nothing: another client controls the terminal.
    var controlled: Bool?
    var controlledBy: TerminalCreator?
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
    /// The local tier signals a process on this machine, so the numbers are this platform's.
    static let names: [String: Int32] = [
        "HUP": SIGHUP, "INT": SIGINT, "QUIT": SIGQUIT, "KILL": SIGKILL, "USR1": SIGUSR1, "USR2": SIGUSR2,
        "TERM": SIGTERM, "STOP": SIGSTOP, "TSTP": SIGTSTP, "CONT": SIGCONT, "WINCH": SIGWINCH,
    ]

    static func number(_ text: String) -> Int32? {
        if let number = Int32(text) { return (1...31).contains(number) ? number : nil }
        var name = text.uppercased()
        if name.hasPrefix("SIG") { name.removeFirst(3) }
        return names[name]
    }
}
