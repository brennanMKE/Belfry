// ProjectVerb.swift

import BelfryProtocol
import Foundation

extension Command {
    /// `project list|show|add|edit|remove|open|status|end` (issue 0183): the server's saved Projects
    /// (`belfry.projects`, 0182 and 0184) and its running Projects (0186), over the local tier.
    func project() async throws -> String {
        guard let action = parsed.positionals.first else {
            throw UsageError("project needs list, show, add, edit, remove, open, status or end")
        }
        guard let allowed = Self.projectFlags[action] else {
            throw UsageError("project needs list, show, add, edit, remove, open, status or end, not \(Format.oneLine(action))")
        }
        for flag in Self.projectFlagNames where parsed.has(flag) && !allowed.contains(flag) {
            let owners = Self.projectFlags.filter { $0.value.contains(flag) }.keys.sorted().joined(separator: ", ")
            throw UsageError("--\(flag) is for \(owners)")
        }
        do {
            switch action {
            case "list":
                try noExtraPositionals(1)
                return try await listProjects()
            case "show": return try await showProject()
            case "add": return try await addProject()
            case "edit": return try await editProject()
            case "remove": return try await removeProject()
            case "open": return try await openProject()
            case "status": return try await projectStatus()
            default: return try await endProject()
            }
        } catch let refusal as DocumentRefusal {
            throw CLIFailure(code: refusal.code == BelfryErrorCode.notFound ? .notFound : .failed, message: Self.problem(refusal),
                             stdout: json ? try BelfryCLI.encode(refusal) : "")
        } catch let refusal as RunRefusal {
            throw CLIFailure(code: refusal.code == BelfryErrorCode.notFound ? .notFound : .failed, message: refusal.error,
                             stdout: json ? try BelfryCLI.encode(refusal) : "")
        } catch LocalTierError.unsupported(let token) {
            let message = token == ServerCapability.projectsRuns
                ? "this server can't run Projects (it lacks \(ServerCapability.projectsRuns)); update it"
                : "this server keeps no Projects (it lacks \(ServerCapability.documents)); update it"
            throw CLIFailure(code: .failed, message: message)
        }
    }

    static let projectFlags: [String: Set<String>] = [
        "list": [], "show": [], "status": [],
        "add": ["folder", "color", "icon", "icon-fallback", "tab", "tab-title", "tab-command", "tab-folder"],
        "edit": ["name", "folder", "color", "icon", "icon-fallback", "tab", "tab-title", "tab-command", "tab-folder", "remove-tab"],
        "remove": ["yes"],
        "open": ["yes", "no-commands", "adopt"],
        "end": ["yes"],
    ]
    static let projectFlagNames = Set(projectFlags.values.flatMap { $0 })
    /// Tries of a write or a start that a change made meanwhile refused.
    static let projectTries = 3

    // MARK: - Saved Projects

    private func listProjects() async throws -> String {
        let list = try await client.documents(BelfryProject.collection)
        var runs: [String: RunSummary] = [:]
        var hasRuns = true
        do {
            for run in try await client.runs().runs { runs[run.projectId] = run }
        } catch LocalTierError.unsupported {
            hasRuns = false
        }
        let entries = list.documents.map { document in
            let summary = ProjectSummaryShape.decode(document.summary)
            return ProjectListEntry(id: document.id, revision: document.revision, modifiedAt: document.modifiedAt,
                                    modifiedBy: document.modifiedBy, name: summary?.name, color: summary?.color,
                                    icon: summary?.icon, folder: summary?.folder, tabs: summary?.tabs,
                                    run: ProjectRuns.normalizedID(document.id).flatMap { runs[$0] })
        }
        if json { return try BelfryCLI.encode(ProjectListOutput(collectionRevision: list.collectionRevision, projects: entries)) }
        guard !entries.isEmpty else { return "no Projects\n" }
        var lines = [["ID", "NAME", "TABS", hasRuns ? "RUN" : nil, "FOLDER"].compactMap { $0 }.joined(separator: "\t")]
        for entry in entries {
            let run = entry.run.map { Self.runState($0.state, running: $0.members.running, total: $0.members.total) } ?? "-"
            lines.append([Format.oneLine(entry.id), entry.name.map(Format.oneLine) ?? "-", entry.tabs.map(String.init) ?? "-",
                          hasRuns ? run : nil, entry.folder.map(Format.oneLine) ?? "-"].compactMap { $0 }.joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func showProject() async throws -> String {
        let id = try projectArgument()
        let (document, project) = try await readProject(id)
        if json { return try BelfryCLI.encode(document) }
        return Self.describe(project, revision: document.revision)
    }

    private func addProject() async throws -> String {
        guard parsed.positionals.count > 1 else { throw UsageError("project add needs <name>") }
        try noExtraPositionals(2)
        let folder = try parsed.value("folder") ?? hostFolder(context.currentDirectory())
        var project = BelfryProject(name: parsed.positionals[1], folder: folder)
        try applyProjectEdits(&project)
        if project.tabs.isEmpty { project.tabs = [BelfryProject.Tab()] }
        try Self.check(project)
        let result = try await client.putDocument(BelfryProject.collection, project.id,
                                                  LocalDocumentPut(body: project.json, summary: project.summary, ifAbsent: true,
                                                                   writeId: Self.newWriteID()))
        if json { return try BelfryCLI.encode(result) }
        return "added \(Format.oneLine(project.name)) as \(Format.oneLine(project.id))\n" + Self.describe(project, revision: result.revision)
    }

    private func editProject() async throws -> String {
        let id = try projectArgument()
        guard Self.projectFlagNames.contains(where: { parsed.has($0) }) else {
            throw UsageError("project edit needs a change: --name, --folder, --color, --icon, --tab, --tab-title, --tab-command, --tab-folder or --remove-tab")
        }
        var tries = 0
        while true {
            tries += 1
            let (document, read) = try await readProject(id)
            var project = read
            try applyProjectEdits(&project)
            try Self.check(project)
            do {
                let result = try await client.putDocument(BelfryProject.collection, document.id,
                                                          LocalDocumentPut(body: project.json, summary: project.summary,
                                                                           ifRevision: document.revision, writeId: Self.newWriteID()))
                if json { return try BelfryCLI.encode(result) }
                return "edited \(Format.oneLine(project.name))\n" + Self.describe(project, revision: result.revision)
            } catch let refusal as DocumentRefusal where refusal.code == BelfryErrorCode.conflict && tries < Self.projectTries {
                continue
            }
        }
    }

    private func removeProject() async throws -> String {
        let id = try projectArgument()
        let (document, project) = try await readProject(id)
        try await confirm(Self.describe(project, revision: document.revision),
                          question: "Remove the Project \(Format.oneLine(project.name))? Its running terminals keep running.",
                          declined: "nothing removed")
        let result = try await client.deleteDocument(BelfryProject.collection, document.id, ifRevision: document.revision,
                                                     writeId: Self.newWriteID())
        if json { return try BelfryCLI.encode(result) }
        return "removed \(Format.oneLine(project.name))\n"
    }

    // MARK: - Running Projects

    private func openProject() async throws -> String {
        let id = try projectArgument()
        let typing = !parsed.has("no-commands")
        var tries = 0
        var adopt = false
        while true {
            tries += 1
            let (document, project) = try await readProject(id)
            let runID = ProjectRuns.normalizedID(project.id) ?? project.id
            if let live = try await liveRun(runID) {
                return try opened(RunStartResponse(started: false, run: live), project: project)
            }
            let commands = typing ? ProjectRuns.commands(of: project) : []
            if adopt {
                try await confirm("", question: "Adopt them into a run of \(Format.oneLine(project.name))? Adopting runs nothing.",
                                  declined: "nothing opened", flag: "adopt")
            } else if !commands.isEmpty {
                try await confirm(Self.plan(project), question: "Run these commands?", declined: "nothing opened")
            }
            let request = adopt
                ? RunStartRequest(definition: RunDefinition(revision: document.revision), adopt: true, adoptOnly: true)
                : RunStartRequest(definition: RunDefinition(revision: document.revision),
                                  commandsHash: typing ? ProjectRuns.commandsHash(commands) : nil, commands: typing ? nil : false)
            do {
                let response = try await client.startRun(runID, request)
                let shown = !json && parsed.has("yes") && !commands.isEmpty && !adopt ? Self.plan(project) : ""
                return shown + (try opened(response, project: project))
            } catch let refusal as RunRefusal where refusal.code == BelfryErrorCode.conflict {
                switch refusal.reason {
                case RunRefusal.Reason.running where !adopt:
                    let count = refusal.terminals?.count ?? 0
                    let ids = (refusal.terminals ?? []).map(Format.oneLine).joined(separator: ", ")
                    let found = "\(count) terminals of \(Format.oneLine(project.name)) run without a run: \(ids)"
                    guard parsed.has("adopt") || (context.isInteractive() && !json) else {
                        throw CLIFailure(code: .failed, message: "\(found); pass --adopt to take them into a run (it runs nothing), or end them",
                                         stdout: json ? try BelfryCLI.encode(refusal) : "")
                    }
                    if !parsed.has("adopt") { context.write(found + "\n") }
                    adopt = true
                case RunRefusal.Reason.nothingToAdopt where adopt:
                    guard tries < Self.projectTries else {
                        throw CLIFailure(code: .failed, message: "\(Format.oneLine(project.name))'s terminals ended while adopting, so nothing ran; open it again",
                                         stdout: json ? try BelfryCLI.encode(refusal) : "")
                    }
                    context.write("\(Format.oneLine(project.name))'s terminals ended meanwhile; read it again.\n")
                    adopt = false
                case RunRefusal.Reason.changed, RunRefusal.Reason.commands:
                    guard tries < Self.projectTries, !parsed.has("yes") else {
                        throw CLIFailure(code: .failed,
                                         message: "\(Format.oneLine(project.name)) changed while opening, so nothing ran; read it and open it again",
                                         stdout: json ? try BelfryCLI.encode(refusal) : "")
                    }
                    context.write("\(Format.oneLine(project.name)) changed meanwhile; read it again.\n")
                default:
                    throw refusal
                }
            }
        }
    }

    private func projectStatus() async throws -> String {
        guard parsed.positionals.count > 1 else {
            let list = try await client.runs()
            if json { return try BelfryCLI.encode(list) }
            guard !list.runs.isEmpty else { return "no running Projects\n" }
            var lines = [["PROJECT", "NAME", "STATE", "CONNECTED"].joined(separator: "\t")]
            for run in list.runs {
                lines.append([run.projectId, Format.oneLine(run.name), Self.runState(run.state, running: run.members.running, total: run.members.total),
                              run.connected.map { Self.connected($0, last: run.lastConnectedAt) } ?? "-"].joined(separator: "\t"))
            }
            return lines.joined(separator: "\n") + "\n"
        }
        let id = try await runID(try projectArgument())
        let status = try await runStatus(id)
        if json { return try BelfryCLI.encode(status) }
        return Self.describe(status)
    }

    private func endProject() async throws -> String {
        let id = try await runID(try projectArgument())
        var tries = 0
        while true {
            tries += 1
            let status = try await runStatus(id)
            guard status.state.isLive else {
                throw CLIFailure(code: .failed, message: "\(Format.oneLine(status.snapshot.name)) isn't running (\(Format.oneLine(status.state.rawValue)))",
                                 stdout: json ? try BelfryCLI.encode(status) : "")
            }
            try await confirm(Self.describe(status), question: "End \(Format.oneLine(status.snapshot.name)) and its running terminals?",
                              declined: "nothing ended")
            do {
                let ended = try await client.endRun(id, membersRevision: status.membersRevision, run: status.id)
                let text = json ? try BelfryCLI.encode(ended) : Self.describe(ended, name: status.snapshot.name)
                guard ended.remaining.isEmpty else {
                    throw CLIFailure(code: .failed, message: "\(ended.remaining.count) terminals still run; this client may not end them",
                                     stdout: text)
                }
                return text
            } catch let refusal as RunRefusal where refusal.reason == RunRefusal.Reason.members {
                guard tries < Self.projectTries, !parsed.has("yes") else {
                    throw CLIFailure(code: .failed,
                                     message: "\(Format.oneLine(status.snapshot.name))'s terminals changed meanwhile, so nothing ended; run it again",
                                     stdout: json ? try BelfryCLI.encode(refusal) : "")
                }
                context.write("Its terminals changed meanwhile; read them again.\n")
            } catch let refusal as RunRefusal where refusal.reason == RunRefusal.Reason.otherRun {
                guard tries < Self.projectTries, !parsed.has("yes") else {
                    throw CLIFailure(code: .failed,
                                     message: "\(Format.oneLine(status.snapshot.name)) was started again meanwhile, so nothing ended; run it again",
                                     stdout: json ? try BelfryCLI.encode(refusal) : "")
                }
                context.write("It was started again meanwhile; read it again.\n")
            }
        }
    }

    // MARK: - Helpers

    private func projectArgument() throws -> String {
        guard parsed.positionals.count > 1 else { throw UsageError("project \(parsed.positionals[0]) needs <id or name>") }
        try noExtraPositionals(2)
        return parsed.positionals[1]
    }

    /// The stored Project named by a UUID in any case (as the server finds one to start: the
    /// lowercase spelling, the uppercase one, then any), or by its exact name when one Project has it.
    private func readProject(_ given: String) async throws -> (Document, BelfryProject) {
        let document = try await projectDocument(given)
        do {
            return (document, try BelfryProject(json: document.body))
        } catch {
            throw CLIFailure(code: .failed, message: "the stored Project \(Format.oneLine(document.id)) can't be read: \(error)")
        }
    }

    private func projectDocument(_ given: String) async throws -> Document {
        if let normalized = ProjectRuns.normalizedID(given) {
            for spelling in [normalized, normalized.uppercased()] {
                do {
                    return try await client.document(BelfryProject.collection, spelling)
                } catch let refusal as DocumentRefusal where refusal.code == BelfryErrorCode.notFound {
                    continue
                }
            }
            let list = try await client.documents(BelfryProject.collection)
            guard let match = list.documents.first(where: { ProjectRuns.normalizedID($0.id) == normalized }) else {
                throw CLIFailure(code: .notFound, message: "no Project \(normalized)")
            }
            return try await client.document(BelfryProject.collection, match.id)
        }
        let list = try await client.documents(BelfryProject.collection)
        let named = list.documents.filter { ProjectSummaryShape.decode($0.summary)?.name == given }
        guard let match = named.first else { throw CLIFailure(code: .notFound, message: "no Project named \(Format.oneLine(given))") }
        guard named.count == 1 else {
            throw CLIFailure(code: .failed, message: "\(named.count) Projects are named \(Format.oneLine(given)); give an id: \(named.map { Format.oneLine($0.id) }.joined(separator: ", "))")
        }
        return try await client.document(BelfryProject.collection, match.id)
    }

    /// The run id for a UUID, or for a stored Project's name.
    private func runID(_ given: String) async throws -> String {
        if let normalized = ProjectRuns.normalizedID(given) { return normalized }
        let (_, project) = try await readProject(given)
        return ProjectRuns.normalizedID(project.id) ?? project.id
    }

    private func runStatus(_ id: String) async throws -> RunStatus {
        do {
            return try await client.run(id)
        } catch let refusal as RunRefusal where refusal.code == BelfryErrorCode.notFound {
            throw CLIFailure(code: .notFound, message: "\(id) isn't running", stdout: json ? try BelfryCLI.encode(refusal) : "")
        }
    }

    private func liveRun(_ id: String) async throws -> RunStatus? {
        do {
            let status = try await client.run(id)
            return status.state.isLive ? status : nil
        } catch let refusal as RunRefusal where refusal.code == BelfryErrorCode.notFound {
            return nil
        }
    }

    /// Asks a person at a terminal, after showing `shown`, unless `--yes` (or `flag`) says yes
    /// already. `--json` never asks.
    private func confirm(_ shown: String, question: String, declined: String, flag: String = "yes") async throws {
        if parsed.has(flag) { return }
        guard context.isInteractive(), !json else {
            throw CLIFailure(code: .failed,
                             message: "`\(context.cliName) project \(parsed.positionals[0])` asks first: run it in a terminal, or pass --\(flag) with the user's go-ahead")
        }
        context.write(shown + question + " [y/N] ")
        let answer = await context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
        guard answer == "y" || answer == "yes" else { throw CLIFailure(code: .failed, message: declined) }
    }

    private func opened(_ response: RunStartResponse, project: BelfryProject) throws -> String {
        if json { return try BelfryCLI.encode(ProjectOpenOutput(response)) }
        let name = Format.oneLine(project.name)
        var lines: [String] = []
        if !response.started {
            lines.append("\(name) is already running; nothing ran.")
        } else if response.adopted {
            lines.append("adopted \(response.run.slots.count(where: { $0.terminal != nil })) running terminals into \(name); nothing ran.")
        } else {
            let made = response.results.count(where: { $0.terminal != nil })
            lines.append("opened \(name): \(made) of \(response.results.count) terminals started.")
            for result in response.results where result.terminal == nil {
                lines.append("  slot \(Format.oneLine(result.slot)) failed: \(Format.oneLine(result.error?.error ?? "status \(result.status)"))")
            }
        }
        return lines.joined(separator: "\n") + "\n" + Self.describe(response.run)
    }

    private func applyProjectEdits(_ project: inout BelfryProject) throws {
        if let name = parsed.value("name") { project.name = name }
        if let folder = parsed.value("folder") { project.folder = folder }
        if let color = parsed.value("color") { project.color = color == "none" ? nil : color }
        if let symbol = parsed.value("icon") {
            project.icon = symbol == "none" ? nil : BelfryProject.Icon(symbol: symbol, fallback: project.icon?.fallback)
        }
        if let fallback = parsed.value("icon-fallback") {
            guard project.icon != nil else { throw UsageError("--icon-fallback needs an --icon") }
            project.icon?.fallback = fallback.isEmpty ? nil : fallback
        }
        for spec in parsed.all("tab") {
            let parts = spec.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let title = parts[0].isEmpty ? nil : parts[0]
            let command = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
            project.tabs.append(BelfryProject.Tab(title: title, command: command))
        }
        func edits(_ flag: String, _ apply: (inout BelfryProject.Tab, String?) -> Void) throws {
            for edit in parsed.all(flag) {
                guard let equals = edit.firstIndex(of: "=") else { throw UsageError("--\(flag) is <tab>=<value>") }
                let index = try tabIndex(String(edit[..<equals]), in: project, flag: flag)
                let value = String(edit[edit.index(after: equals)...])
                apply(&project.tabs[index], value.isEmpty ? nil : value)
            }
        }
        try edits("tab-title") { $0.title = $1 }
        try edits("tab-command") { $0.command = $1 }
        try edits("tab-folder") { $0.folder = $1 }
        let removing = try Set(parsed.all("remove-tab").map { try tabIndex($0, in: project, flag: "remove-tab") })
        project.tabs = project.tabs.enumerated().filter { !removing.contains($0.offset) }.map(\.element)
    }

    /// A Tab by its number in `show` (from 1) or its id, in any case.
    private func tabIndex(_ given: String, in project: BelfryProject, flag: String) throws -> Int {
        if let number = Int(given), (1...project.tabs.count).contains(number) { return number - 1 }
        if let uuid = UUID(uuidString: given), let index = project.tabs.firstIndex(where: { UUID(uuidString: $0.id) == uuid }) {
            return index
        }
        throw UsageError("--\(flag): no Tab \(Format.oneLine(given)); the Project has \(project.tabs.count) (`project show` numbers them)")
    }

    /// The current folder as the Project keeps it: under `$HOME` as `~/...`.
    private func hostFolder(_ path: String) throws -> String {
        guard path.hasPrefix("/") else { throw UsageError("can't tell the current folder; pass --folder") }
        if let home = context.environment["HOME"], home.count > 1, home.hasPrefix("/") {
            let home = home.hasSuffix("/") ? String(home.dropLast()) : home
            if path == home { return "~" }
            if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        }
        return path
    }

    private static func check(_ project: BelfryProject) throws {
        let problems = project.problems()
        guard problems.isEmpty else {
            throw UsageError("the Project " + problems.prefix(3).map(\.description).joined(separator: "; "))
        }
    }

    private static func newWriteID() -> String { UUID().uuidString.lowercased() }

    // MARK: - Text

    static func describe(_ project: BelfryProject, revision: UInt64) -> String {
        var lines = ["\(Format.oneLine(project.name)) (\(Format.oneLine(project.id)), revision \(revision))",
                     "folder: \(Format.oneLine(project.folder))"]
        if let color = project.color { lines.append("color: \(Format.oneLine(color))") }
        if let icon = project.icon {
            lines.append("icon: \(Format.oneLine(icon.symbol))" + (icon.fallback.map { " (\(Format.oneLine($0)))" } ?? ""))
        }
        if !project.extensions.isEmpty { lines.append("extensions: \(project.extensions.keys.sorted().map(Format.oneLine).joined(separator: ", "))") }
        lines.append(project.tabs.isEmpty ? "no Tabs" : "Tabs:")
        lines += tabLines(project)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Each Tab: its number, title and folder, then its command's lines, each shown with every
    /// control character spelled out, so what will be typed can't hide.
    static func tabLines(_ project: BelfryProject, onlyCommands: Bool = false) -> [String] {
        var lines: [String] = []
        for (index, tab) in project.tabs.enumerated() where !onlyCommands || tab.command != nil {
            let folder = tab.folder.map { " in \(Format.oneLine($0))" } ?? ""
            lines.append("  \(index + 1). \(tab.title.map(Format.oneLine) ?? "(untitled)")\(folder)  [\(Format.oneLine(tab.id))]")
            if let command = tab.command {
                lines += Format.commandLines(command).map { "       $ " + $0 }
            }
        }
        return lines
    }

    static func plan(_ project: BelfryProject) -> String {
        (["Opening \(Format.oneLine(project.name)) types these commands into new login shells in \(Format.oneLine(project.folder)):"]
            + tabLines(project, onlyCommands: true)).joined(separator: "\n") + "\n"
    }

    static func runState(_ state: RunState, running: Int, total: Int) -> String {
        state.isLive ? "\(Format.oneLine(state.rawValue)) \(running)/\(total)" : Format.oneLine(state.rawValue)
    }

    static func connected(_ connections: [RunConnection], last: Date?) -> String {
        guard connections.isEmpty else { return connections.map { Format.oneLine($0.name) }.joined(separator: ", ") }
        return last.map { "nobody since \(ISO8601DateFormatter().string(from: $0))" } ?? "nobody"
    }

    static func describe(_ status: RunStatus) -> String {
        let running = status.slots.count(where: { $0.state == .running })
        let dates = ISO8601DateFormatter()
        var lines = [
            "\(Format.oneLine(status.snapshot.name)): \(Format.oneLine(status.state.rawValue)), \(running) of \(status.slots.count) terminals running",
            "project \(Format.oneLine(status.projectId)), run \(Format.oneLine(status.id)), members revision \(status.membersRevision)",
            "started \(dates.string(from: status.startedAt)) by \(Format.oneLine(status.startedBy.kind)):\(Format.oneLine(status.startedBy.name))"
                + (status.endedAt.map { ", ended \(dates.string(from: $0))" } ?? ""),
            "connected: \(connected(status.connected, last: status.lastConnectedAt))",
        ]
        guard !status.slots.isEmpty else { return lines.joined(separator: "\n") + "\n" }
        lines.append(["#", "TERMINAL", "STATE", "TITLE", "CONTROLLER", "SLOT"].joined(separator: "\t"))
        for (index, slot) in status.slots.enumerated() {
            var state = Format.oneLine(slot.state.rawValue)
            if let code = slot.exitCode { state += "(\(code))" }
            lines.append([String(index + 1), slot.terminal.map(Format.oneLine) ?? "-", state, slot.title.map(Format.oneLine) ?? "-",
                          slot.controller.map(Format.oneLine) ?? "-", Format.oneLine(slot.slot)].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func describe(_ ended: RunEndResponse, name: String) -> String {
        var lines = ["\(Format.oneLine(name)): \(Format.oneLine(ended.state.rawValue))"]
        for result in ended.results {
            let why = result.error.map { ": \(Format.oneLine($0.error))" } ?? ""
            lines.append("  \(result.terminal.map(Format.oneLine) ?? Format.oneLine(result.slot)) \(Format.oneLine(result.outcome))\(why)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension Format {
    /// A command as the lines a shell would take, split where it would press Return (`\n`, `\r`,
    /// `\r\n`), with every other unsafe character spelled out (`^I`, `^[`, `<U+202E>`) instead of
    /// collapsed, since a Tab or an escape typed into a shell does something.
    static func commandLines(_ command: String) -> [String] {
        var lines: [String] = []
        var line = ""
        var afterReturn = false
        for scalar in command.unicodeScalars {
            if scalar == "\n", afterReturn {
                afterReturn = false
                continue
            }
            afterReturn = scalar == "\r"
            if scalar == "\n" || scalar == "\r" {
                lines.append(line)
                line = ""
                continue
            }
            if !DisplayText.isUnsafe(scalar) {
                line.unicodeScalars.append(scalar)
            } else if scalar.value < 0x20 {
                line += "^" + String(UnicodeScalar(UInt8(scalar.value + 0x40)))
            } else if scalar.value == 0x7F {
                line += "^?"
            } else {
                line += String(format: "<U+%04X>", scalar.value)
            }
        }
        if !line.isEmpty || lines.isEmpty { lines.append(line) }
        return lines
    }
}

/// A `belfry.projects` summary as `BelfryProject.summary` writes it; nil for anything else.
struct ProjectSummaryShape: Decodable {
    var name: String
    var color: String?
    var icon: RunIcon?
    var folder: String
    var tabs: Int

    static func decode(_ summary: String?) -> ProjectSummaryShape? {
        guard let summary, summary.utf8.count <= 4096, !JSONNesting.exceeds(Array(summary.utf8), depth: 3) else { return nil }
        return try? JSONDecoder().decode(ProjectSummaryShape.self, from: Data(summary.utf8))
    }
}

struct ProjectListEntry: Encodable {
    var id: String
    var revision: UInt64
    var modifiedAt: Date
    var modifiedBy: DocumentWriter
    var name: String?
    var color: String?
    var icon: RunIcon?
    var folder: String?
    var tabs: Int?
    var run: RunSummary?
}

struct ProjectListOutput: Encodable {
    var collectionRevision: UInt64
    var projects: [ProjectListEntry]
}

/// `RunStartResponse` without the created terminals' secrets.
struct ProjectOpenOutput: Encodable {
    struct Result: Encodable {
        var slot: String
        var status: Int
        var terminal: String?
        var error: ErrorBody?
    }

    var started: Bool
    var adopted: Bool
    var run: RunStatus
    var results: [Result]

    init(_ response: RunStartResponse) {
        started = response.started
        adopted = response.adopted
        run = response.run
        results = response.results.map { Result(slot: $0.slot, status: $0.status, terminal: $0.terminal?.terminal.id, error: $0.error) }
    }
}
