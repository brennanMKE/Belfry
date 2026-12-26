// ProjectRuns.swift

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Running Projects (issue 0186): a run is a Project whose terminals Belfry keeps together, at
/// most one live per Project id, on the device API (`BelfryPaths.runs`) and the local tier
/// (`BelfryLocalPaths.runs`). See "Running Projects" in docs/batty-integration.md.
public enum ProjectRuns {
    /// The labels the server puts on every member: the run's id, its Project's id and its slot.
    public static let runLabel = "belfry.run"
    public static let projectLabel = "belfry.project"
    public static let slotLabel = "belfry.slot"
    /// Labels Batty 1.6.x put on a Project's terminals; read when finding and adopting them.
    public static let legacyProjectLabel = "batty.project"
    public static let legacySlotLabel = "batty.slot"

    /// `from` in a start that rebuilds a `lost` run from its kept slots.
    public static let fromArrangement = "arrangement"

    public static let maxArrangementBytes = 64 * 1024
    public static let arrangementDepth = 32
    /// Runs the server keeps; past it the oldest that isn't live goes.
    public static let maxRuns = 256
    /// Terminals one members request may add.
    public static let maxMembersPerRequest = 64

    static let hashPrefix = "belfry.commands/1\n"

    /// The approval hash (`commandsHash`): lowercase hex SHA-256 of the UTF-8 text
    /// `"belfry.commands/1\n"` followed, for each command that will run in slot order, by
    /// `"<bytes of slot>:<slot>\n<bytes of command>:<command>\n"` (byte counts in decimal). Slots
    /// without a command are left out; no commands hash the prefix alone.
    public static func commandsHash(_ commands: [(slot: String, command: String)]) -> String {
        var text = hashPrefix
        for (slot, command) in commands {
            text += "\(slot.utf8.count):\(slot)\n\(command.utf8.count):\(command)\n"
        }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The hash of what a start from `project` would type: each Tab with a command, in order.
    public static func commandsHash(for project: BelfryProject) -> String {
        commandsHash(project.tabs.compactMap { tab in tab.command.map { (tab.id, $0) } })
    }

    /// The commands of `project`'s Tabs, in order, for `commandsHash(_:)`.
    public static func commands(of project: BelfryProject) -> [(slot: String, command: String)] {
        project.tabs.compactMap { tab in tab.command.map { (tab.id, $0) } }
    }

    /// A start's own `labels` and `slotLabels` may not use keys with this prefix.
    public static let reservedLabelPrefix = "belfry."

    /// A Project id in the form the server uses for it everywhere (issue 0196): the lowercase
    /// form of the UUID it spells, in any case. Nil for anything but a UUID.
    public static func normalizedID(_ id: String) -> String? {
        guard id.utf8.count == 36, let uuid = UUID(uuidString: id) else { return nil }
        return uuid.uuidString.lowercased()
    }

    /// Whether `labels` mark a terminal as belonging to Project `projectId`, in any case.
    public static func isLabelled(_ labels: [String: String], for projectId: String) -> Bool {
        let wanted = normalizedID(projectId) ?? projectId
        return [labels[projectLabel], labels[legacyProjectLabel]].contains { value in
            value.map { (normalizedID($0) ?? $0) == wanted } ?? false
        }
    }

    /// The slot a terminal's labels name, if any.
    public static func slot(in labels: [String: String]) -> String? {
        labels[slotLabel] ?? labels[legacySlotLabel]
    }
}

extension BelfryPaths {
    /// GET `RunList` (issue 0186).
    public static let runs = "/v1/runs"
    /// POST `RunStartRequest` → `RunStartResponse`; GET `RunStatus`; DELETE `?membersRevision=N` → `RunEndResponse`.
    public static func projectRun(_ projectId: String) -> String { "/v1/projects/\(projectId)/run" }
    /// POST `RunMembersRequest` → `RunStatus`.
    public static func runMembers(_ projectId: String) -> String { "\(projectRun(projectId))/members" }
    /// PUT `RunArrangementPut` → `RunArrangementResult`.
    public static func runArrangement(_ projectId: String) -> String { "\(projectRun(projectId))/arrangement" }
    /// DELETE → `RunStatus`: drops a slot that isn't running.
    public static func runSlot(_ projectId: String, _ slot: String) -> String { "\(projectRun(projectId))/slots/\(slot)" }
    /// POST `RunRestartRequest` → `RunStatus`.
    public static func runSlotRestart(_ projectId: String, _ slot: String) -> String { "\(runSlot(projectId, slot))/restart" }
}

extension BelfryLocalPaths {
    /// The local tier's run routes: the device API's (`BelfryPaths.runs`) under `/v1/local`.
    public static let runs = "/v1/local/runs"
    public static func projectRun(_ projectId: String) -> String { "/v1/local/projects/\(projectId)/run" }
    public static func runMembers(_ projectId: String) -> String { "\(projectRun(projectId))/members" }
    public static func runArrangement(_ projectId: String) -> String { "\(projectRun(projectId))/arrangement" }
    public static func runSlot(_ projectId: String, _ slot: String) -> String { "\(projectRun(projectId))/slots/\(slot)" }
    public static func runSlotRestart(_ projectId: String, _ slot: String) -> String { "\(runSlot(projectId, slot))/restart" }
}

extension ServerCapability {
    /// Running Projects (issue 0186): the run routes on the device API and the local tier. A
    /// server without it answers them 404.
    public static let projectsRuns = "projects.runs"
    /// `RunStartRequest.adoptOnly` (issue 0244): adopt the Project's running terminals, or start
    /// nothing and answer `409 conflict` with reason `nothingToAdopt`. A server without it
    /// ignores the field and may start the Project, so a client checks for it first.
    public static let projectsRunsAdoptOnly = "projects.runs.adoptOnly"
    /// `RunStartRequest.requestID` (issue 0239): a repeated start answers the first one's answer
    /// and starts nothing, across a hand-off and a restart. A server without it ignores the field.
    public static let projectsRunsStartOnce = "projects.runs.startOnce"
    /// An end's `run` query item (issue 0252): the id of the run the client means to end. When it
    /// isn't the Project's run, the end is `409 conflict` with reason `otherRun` and ends nothing.
    /// A server without it ignores the item, so a client checks for it first.
    public static let projectsRunsEndNamesRun = "projects.runs.endNamesRun"
    /// `RunRestartRequest.requestID` (issue 0251): a repeated slot restart answers the first one's
    /// answer and starts nothing, across a hand-off and a restart. A server without it ignores the
    /// field and restarts the slot again.
    public static let projectsRunsRestartOnce = "projects.runs.restartOnce"
    /// `RunRestartRequest.replaces` (issue 0251): when the slot's terminal is another one, the
    /// restart is `409 conflict` with reason `slotMoved` and starts nothing. `""` names an empty
    /// slot: once the slot has a terminal, `slotMoved`. A server without it ignores the field.
    public static let projectsRunsRestartReplaces = "projects.runs.restartReplaces"
    /// `RunRestartRequest.client`, `columns` and `rows` (issue 0254): the restarted terminal gets
    /// them as a start's terminals do. A server without it ignores them.
    public static let projectsRunsRestartSize = "projects.runs.restartSize"
    /// A run start (and `adopt`, `adoptOnly`) leaves out the terminals an end has begun ending
    /// (issue 0253): it never adopts one, `adoptOnly` with only those is `nothingToAdopt`, and a
    /// plain start starts the Project as if they had exited; `POST .../run/members` refuses them
    /// `notRunning`. A server without it counts them as running until they exit (a few seconds
    /// after an end).
    public static let projectsRunsStartSkipsEnding = "projects.runs.startSkipsEnding"
}

/// Where a start's definition comes from: exactly one of `revision` (the `belfry.projects`
/// document's revision the client read and showed) and `inline` (a Project's JSON text in
/// Belfry's format, docs/project-format.md).
public struct RunDefinition: Codable, Sendable, Equatable {
    public var revision: UInt64?
    public var inline: String?

    public init(revision: UInt64? = nil, inline: String? = nil) {
        self.revision = revision
        self.inline = inline
    }
}

public struct RunStartRequest: Codable, Sendable, Equatable {
    /// Required, except with `from: "arrangement"`, which uses the run's snapshot without it.
    public var definition: RunDefinition?
    /// `ProjectRuns.commandsHash` of the commands the client showed; needed when any will run.
    public var commandsHash: String?
    /// False opens the shells without typing their commands. Default true.
    public var commands: Bool?
    /// Take the Project's running terminals into a new run, running nothing.
    public var adopt: Bool?
    /// Adopt as `adopt` does, but when none of the Project's terminals runs, refuse with reason
    /// `nothingToAdopt` and start nothing, whatever the definition and `commandsHash` say
    /// (`ServerCapability.projectsRunsAdoptOnly`).
    public var adoptOnly: Bool?
    /// `"arrangement"` rebuilds a `lost` run's slots.
    public var from: String?
    /// `CreateTerminalRequest.client` for the terminals it starts.
    public var client: String?
    public var columns: Int?
    public var rows: Int?
    /// Labels for every terminal the start (or a later restart of a slot) creates, checked as a
    /// create's together with the run's own; no `belfry.` keys (issue 0196).
    public var labels: [String: String]?
    /// Labels for one slot's terminal, by slot, over `labels`; each must name a slot the start makes.
    public var slotLabels: [String: [String: String]]?
    /// Tags for every terminal the start (or a later restart) creates.
    public var tags: [String]?
    /// The run's first arrangement, written with the start (revision 1, or the kept one plus 1
    /// for `from: "arrangement"`); checked as `RunArrangementPut.arrangement`. Ignored when a live
    /// run is returned.
    public var arrangement: String?
    /// Makes the start safe to repeat (issue 0239, `ServerCapability.projectsRunsStartOnce`), with
    /// `CreateRequestID`'s rules: a start that repeats an id the same caller used within
    /// `CreateRequestID.window` gets the first start's answer and starts nothing, even after that
    /// run ended.
    public var requestID: String?

    public init(definition: RunDefinition? = nil, commandsHash: String? = nil, commands: Bool? = nil, adopt: Bool? = nil,
                from: String? = nil, client: String? = nil, columns: Int? = nil, rows: Int? = nil,
                labels: [String: String]? = nil, slotLabels: [String: [String: String]]? = nil, tags: [String]? = nil,
                arrangement: String? = nil, adoptOnly: Bool? = nil, requestID: String? = nil) {
        self.requestID = requestID
        self.adoptOnly = adoptOnly
        self.labels = labels
        self.slotLabels = slotLabels
        self.tags = tags
        self.arrangement = arrangement
        self.definition = definition
        self.commandsHash = commandsHash
        self.commands = commands
        self.adopt = adopt
        self.from = from
        self.client = client
        self.columns = columns
        self.rows = rows
    }
}

/// A run's state: `running` while it is live (a member runs, or it was adopted or joined),
/// `ending` during an end, `ended` once ended or every member has exited, `lost` when the
/// server restarted under it (its members are gone; its slots and arrangement are kept).
public enum RunState: BelfryOpenEnum {
    case running, ending, ended, lost
    case unknown(String)

    public static let allCases: [RunState] = [.running, .ending, .ended, .lost]

    public var rawValue: String {
        switch self {
        case .running: "running"
        case .ending: "ending"
        case .ended: "ended"
        case .lost: "lost"
        case .unknown(let value): value
        }
    }


    /// `running` or `ending`: a start returns it rather than starting.
    public var isLive: Bool { self == .running || self == .ending }
}

/// A slot's terminal: `running`, `exited` (with `RunSlot.exitCode` when known; also a terminal
/// that ended and was forgotten or whose record was dropped), `lost` (it vanished with no exit
/// recorded, as after a restart without a hand-off), or `empty` (no terminal: adopted Tabs,
/// failed creates).
public enum RunSlotState: BelfryOpenEnum {
    case running, exited, lost, empty
    case unknown(String)

    public static let allCases: [RunSlotState] = [.running, .exited, .lost, .empty]

    public var rawValue: String {
        switch self {
        case .running: "running"
        case .exited: "exited"
        case .lost: "lost"
        case .empty: "empty"
        case .unknown(let value): value
        }
    }

}

public struct RunIcon: Codable, Sendable, Equatable {
    public var symbol: String
    public var fallback: String?

    public init(symbol: String, fallback: String? = nil) {
        self.symbol = symbol
        self.fallback = fallback
    }
}

/// What every client may list of a run's definition, as it was at start.
public struct RunSnapshotSummary: Codable, Sendable, Equatable {
    public var name: String
    public var color: String?
    public var icon: RunIcon?
    public var folder: String
    /// Tabs in the definition.
    public var tabs: Int
    /// The `belfry.projects` revision it started from; nil for an inline definition.
    public var revision: UInt64?

    public init(name: String, color: String? = nil, icon: RunIcon? = nil, folder: String, tabs: Int, revision: UInt64? = nil) {
        self.name = name
        self.color = color
        self.icon = icon
        self.folder = folder
        self.tabs = tabs
        self.revision = revision
    }
}

public struct RunSlot: Codable, Sendable, Equatable {
    /// The Tab's id (0184), or one the server gave a terminal that joined without one.
    public var slot: String
    /// Nil for an `empty` slot and for one this device may not see.
    public var terminal: String?
    public var state: RunSlotState
    public var exitCode: Int32?
    /// The Tab's name: the terminal's description, else its title, else the definition's.
    public var title: String?
    public var controller: String?
    public var controlledBy: TerminalCreator?
    public var lastControlledAt: Date?
    public var lastControlledBy: TerminalCreator?
    public var creator: TerminalCreator?
    /// False when this device may not see the slot's terminal: only `slot` and `state` are given.
    public var visible: Bool
    /// The Tab's command from the run's snapshot, for a caller with `controlOwn` (issue 0196), so
    /// any of them can show it before a restart. Nil for a slot that isn't a Tab or has none.
    public var command: String?
    /// The slot's live terminal's `TerminalInfo.inputNotTyped` (issue 0242): its command wasn't
    /// typed. Nil otherwise, for a slot this device may not see, and from older servers.
    public var inputNotTyped: InputNotTyped?
    /// The folder a restart of the slot starts its terminal in (issue 0254): the Tab's folder from
    /// the run's snapshot, else the folder the slot's terminal started in, else the Project's. As
    /// the definition gives it, so it may begin with `~`. Nil for a slot this device may not see,
    /// and from older servers.
    public var folder: String?

    public init(slot: String, terminal: String? = nil, state: RunSlotState, exitCode: Int32? = nil, title: String? = nil,
                controller: String? = nil, controlledBy: TerminalCreator? = nil, lastControlledAt: Date? = nil,
                lastControlledBy: TerminalCreator? = nil, creator: TerminalCreator? = nil, visible: Bool = true,
                command: String? = nil, inputNotTyped: InputNotTyped? = nil, folder: String? = nil) {
        self.folder = folder
        self.command = command
        self.inputNotTyped = inputNotTyped
        self.slot = slot
        self.terminal = terminal
        self.state = state
        self.exitCode = exitCode
        self.title = title
        self.controller = controller
        self.controlledBy = controlledBy
        self.lastControlledAt = lastControlledAt
        self.lastControlledBy = lastControlledBy
        self.creator = creator
        self.visible = visible
    }

    private enum CodingKeys: String, CodingKey {
        case slot, terminal, state, exitCode, title, controller, controlledBy, lastControlledAt, lastControlledBy, creator, visible, command
        case inputNotTyped, folder
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(slot: try c.decode(String.self, forKey: .slot), terminal: try c.decodeIfPresent(String.self, forKey: .terminal),
                  state: try c.decode(RunSlotState.self, forKey: .state), exitCode: try c.decodeIfPresent(Int32.self, forKey: .exitCode),
                  title: try c.decodeIfPresent(String.self, forKey: .title),
                  controller: try c.decodeIfPresent(String.self, forKey: .controller),
                  controlledBy: try c.decodeIfPresent(TerminalCreator.self, forKey: .controlledBy),
                  lastControlledAt: try c.decodeIfPresent(Date.self, forKey: .lastControlledAt),
                  lastControlledBy: try c.decodeIfPresent(TerminalCreator.self, forKey: .lastControlledBy),
                  creator: try c.decodeIfPresent(TerminalCreator.self, forKey: .creator),
                  visible: try c.decodeIfPresent(Bool.self, forKey: .visible) ?? true,
                  command: try c.decodeIfPresent(String.self, forKey: .command),
                  inputNotTyped: try c.decodeIfPresent(InputNotTyped.self, forKey: .inputNotTyped),
                  folder: try c.decodeIfPresent(String.self, forKey: .folder))
    }
}

/// A client in control of some of a run's terminals.
public struct RunConnection: Codable, Sendable, Equatable {
    public var controlledBy: TerminalCreator?
    /// The controller's display name.
    public var name: String
    public var slots: [String]

    public init(controlledBy: TerminalCreator?, name: String, slots: [String]) {
        self.controlledBy = controlledBy
        self.name = name
        self.slots = slots
    }
}

/// `GET .../run`.
public struct RunStatus: Codable, Sendable, Equatable {
    public var id: String
    public var projectId: String
    public var state: RunState
    /// Changes whenever a member joins or leaves (a slot is added, restarted or removed).
    public var membersRevision: UInt64
    public var snapshot: RunSnapshotSummary
    public var slots: [RunSlot]
    /// Who controls its terminals now.
    public var connected: [RunConnection]
    /// When nobody controls any of them: when the last controller detached. Nil while connected.
    public var lastConnectedAt: Date?
    /// The client's opaque JSON text; nil until written, and after an end.
    public var arrangement: String?
    public var arrangementRevision: UInt64
    public var startedAt: Date
    public var startedBy: DocumentWriter
    public var endedAt: Date?

    public init(id: String, projectId: String, state: RunState, membersRevision: UInt64, snapshot: RunSnapshotSummary,
                slots: [RunSlot], connected: [RunConnection], lastConnectedAt: Date? = nil, arrangement: String? = nil,
                arrangementRevision: UInt64, startedAt: Date, startedBy: DocumentWriter, endedAt: Date? = nil) {
        self.id = id
        self.projectId = projectId
        self.state = state
        self.membersRevision = membersRevision
        self.snapshot = snapshot
        self.slots = slots
        self.connected = connected
        self.lastConnectedAt = lastConnectedAt
        self.arrangement = arrangement
        self.arrangementRevision = arrangementRevision
        self.startedAt = startedAt
        self.startedBy = startedBy
        self.endedAt = endedAt
    }
}

public struct RunSlotResult: Codable, Sendable, Equatable {
    public var slot: String
    /// What a single create would have answered: 201, or the refusal's status.
    public var status: Int
    public var terminal: CreatedTerminal?
    public var error: ErrorBody?

    public init(slot: String, status: Int, terminal: CreatedTerminal? = nil, error: ErrorBody? = nil) {
        self.slot = slot
        self.status = status
        self.terminal = terminal
        self.error = error
    }
}

public struct RunStartResponse: Codable, Sendable, Equatable {
    /// False when a live run was already there: nothing was started.
    public var started: Bool
    public var adopted: Bool
    public var run: RunStatus
    /// One per terminal the start created, in slot order; empty when nothing was created.
    public var results: [RunSlotResult]

    public init(started: Bool, adopted: Bool = false, run: RunStatus, results: [RunSlotResult] = []) {
        self.started = started
        self.adopted = adopted
        self.run = run
        self.results = results
    }
}

public struct RunMemberCounts: Codable, Sendable, Equatable {
    public var total: Int
    public var running: Int
    public var exited: Int
    public var lost: Int
    public var empty: Int

    public init(total: Int = 0, running: Int = 0, exited: Int = 0, lost: Int = 0, empty: Int = 0) {
        self.total = total
        self.running = running
        self.exited = exited
        self.lost = lost
        self.empty = empty
    }
}

public struct RunSummary: Codable, Sendable, Equatable {
    public var id: String
    public var projectId: String
    public var name: String
    public var color: String?
    public var icon: RunIcon?
    public var state: RunState
    public var members: RunMemberCounts
    public var membersRevision: UInt64
    public var arrangementRevision: UInt64
    /// As `RunStatus.connected` (issue 0196); nil from older servers.
    public var connected: [RunConnection]?
    /// As `RunStatus.lastConnectedAt`.
    public var lastConnectedAt: Date?

    public init(id: String, projectId: String, name: String, color: String? = nil, icon: RunIcon? = nil, state: RunState,
                members: RunMemberCounts, membersRevision: UInt64, arrangementRevision: UInt64,
                connected: [RunConnection]? = nil, lastConnectedAt: Date? = nil) {
        self.connected = connected
        self.lastConnectedAt = lastConnectedAt
        self.id = id
        self.projectId = projectId
        self.name = name
        self.color = color
        self.icon = icon
        self.state = state
        self.members = members
        self.membersRevision = membersRevision
        self.arrangementRevision = arrangementRevision
    }
}

/// `GET /v1/runs`: every run the server keeps (live or not) that the caller may see, by Project id.
public struct RunList: Codable, Sendable, Equatable {
    public var runs: [RunSummary]

    public init(runs: [RunSummary]) {
        self.runs = runs
    }
}

public struct RunMembersRequest: Codable, Sendable, Equatable {
    public var terminals: [String]

    public init(terminals: [String]) {
        self.terminals = terminals
    }
}

public struct RunRestartRequest: Codable, Sendable, Equatable {
    /// `ProjectRuns.commandsHash` of the slot's command alone; needed when it has one.
    public var commandsHash: String?
    /// False opens the shell without typing the command.
    public var commands: Bool?
    /// Makes the restart safe to repeat (issue 0251, `ServerCapability.projectsRunsRestartOnce`),
    /// with `CreateRequestID`'s rules: a restart that repeats an id the same caller used within
    /// `CreateRequestID.window` gets the first restart's answer and starts nothing. Kept apart from
    /// start ids, so the same id on a start and a restart names two requests.
    public var requestID: String?
    /// The terminal id the client means to replace, the slot's terminal it last read (issue 0251,
    /// `ServerCapability.projectsRunsRestartReplaces`). When the slot's terminal is another one
    /// (or none), the restart is `409 conflict` with reason `slotMoved` and starts nothing. `""`
    /// says the client read the slot empty: when the slot has a terminal now, `slotMoved`.
    public var replaces: String?
    /// As `RunStartRequest.client`, `columns` and `rows`, for the restarted terminal (issue 0254,
    /// `ServerCapability.projectsRunsRestartSize`). A server without it ignores them and starts
    /// the terminal at 80 by 24.
    public var client: String?
    public var columns: Int?
    public var rows: Int?

    public init(commandsHash: String? = nil, commands: Bool? = nil, requestID: String? = nil, replaces: String? = nil,
                client: String? = nil, columns: Int? = nil, rows: Int? = nil) {
        self.client = client
        self.columns = columns
        self.rows = rows
        self.commandsHash = commandsHash
        self.commands = commands
        self.requestID = requestID
        self.replaces = replaces
    }
}

/// A conditional arrangement write: `ifRevision` is the revision last read (0 before the first
/// write); `writeId` as for documents (0182), so a retried write answers the first result.
public struct RunArrangementPut: Codable, Sendable, Equatable {
    public var arrangement: String
    public var ifRevision: UInt64
    public var writeId: String

    public init(arrangement: String, ifRevision: UInt64, writeId: String) {
        self.arrangement = arrangement
        self.ifRevision = ifRevision
        self.writeId = writeId
    }
}

public struct RunArrangementResult: Codable, Sendable, Equatable {
    public var run: String
    public var arrangementRevision: UInt64

    public init(run: String, arrangementRevision: UInt64) {
        self.run = run
        self.arrangementRevision = arrangementRevision
    }
}

/// What an end did to one member: `ended`, `refused` (this caller may not end it; `error` says
/// why) or `notRunning`.
public struct RunEndResult: Codable, Sendable, Equatable {
    public static let ended = "ended"
    public static let refused = "refused"
    public static let notRunning = "notRunning"

    public var slot: String
    public var terminal: String?
    public var outcome: String
    public var error: ErrorBody?

    public init(slot: String, terminal: String?, outcome: String, error: ErrorBody? = nil) {
        self.slot = slot
        self.terminal = terminal
        self.outcome = outcome
        self.error = error
    }
}

public struct RunEndResponse: Codable, Sendable, Equatable {
    /// `ended` when nothing remains; `running` when members this caller may not end still run.
    public var state: RunState
    public var membersRevision: UInt64
    public var results: [RunEndResult]
    /// Slots still running.
    public var remaining: [String]

    public init(state: RunState, membersRevision: UInt64, results: [RunEndResult], remaining: [String]) {
        self.state = state
        self.membersRevision = membersRevision
        self.results = results
        self.remaining = remaining
    }
}

/// A refused run request: an `ErrorBody` with `reason` (`RunRefusal.Reason`), the current
/// `revision` it was refused against, and the `terminals` concerned.
public struct RunRefusal: Codable, Sendable, Equatable, Error, CustomStringConvertible {
    public var error: String
    public var code: String
    public var reason: String?
    /// For `changed`: the definition's revision now; `members`: the run's `membersRevision`;
    /// `arrangement`: its `arrangementRevision`.
    public var revision: UInt64?
    /// For `running` and the adopt or members `not_permitted`: the terminal ids.
    public var terminals: [String]?

    public init(error: String, code: String, reason: String? = nil, revision: UInt64? = nil, terminals: [String]? = nil) {
        self.error = error
        self.code = code
        self.reason = reason
        self.revision = revision
        self.terminals = terminals
    }

    public var description: String { error }

    /// `RunRefusal.reason` values; new ones may be added.
    public enum Reason {
        /// Terminals labelled for the Project run with no live run: adopt them, or end them.
        public static let running = "running"
        /// The stored definition's revision isn't the one named (or it is gone).
        public static let changed = "changed"
        /// `commandsHash` is missing or doesn't match the commands that would run.
        public static let commands = "commands"
        /// `membersRevision` is stale.
        public static let members = "members"
        /// `ifRevision` isn't the arrangement's revision.
        public static let arrangement = "arrangement"
        /// The run isn't live (or is ending), so it takes no members, restarts or arrangement.
        public static let notRunning = "notRunning"
        /// `from: arrangement` needs a `lost` run.
        public static let notLost = "notLost"
        /// The slot's terminal is running.
        public static let slotRunning = "slotRunning"
        /// An `adoptOnly` start found none of the Project's terminals running; nothing started.
        public static let nothingToAdopt = "nothingToAdopt"
        /// A repeated `requestID` whose first start (or slot restart, issue 0251) was cut off by a
        /// server restart after it may have created terminals and typed their commands; nothing
        /// was started now (issue 0239).
        public static let interrupted = "interrupted"
        /// An end named a run (`run`) that isn't the Project's run; nothing ended (issue 0252).
        public static let otherRun = "otherRun"
        /// A restart named the terminal it replaces (`replaces`) and the slot's terminal is
        /// another one, or none; nothing was started (issue 0251).
        public static let slotMoved = "slotMoved"
    }
}
