// PromptEvents.swift

import BelfryProtocol
import Foundation

/// One line of `promptwatch`'s output, format version 1 (`issues/0024.md` of the Windows project).
/// A missing field means unknown. Paths, identifiers and window owners are not read: they are
/// claims Belfry has no use for and never relays.
struct PromptEvent: Decodable, Sendable, Equatable {
    static let version = 1
    /// The longest line; `promptwatch` stays under it.
    static let maxLineBytes = 64 << 10

    enum Kind: String {
        case appeared, updated, cleared, ready, blind
    }

    struct Program: Decodable, Sendable, Equatable {
        var pid: Int32
        /// Microseconds since 1970.
        var start: UInt64
    }

    struct Process: Decodable, Sendable, Equatable {
        var pid: Int32
        var start: UInt64?
        var name: String?
        /// From the nearest parent up.
        var parents: [Program]?
    }

    var v: Int
    var event: String
    var id: String?
    var firstSeen: String?
    var time: String?
    var kind: String?
    var permission: String?
    var state: String?
    var accessing: Process?
    var responsible: Process?
    var complete: Bool?

    /// Nil for a line that isn't an event of this version.
    init?(line: Data) {
        guard line.count <= Self.maxLineBytes, let event = try? JSONDecoder().decodeUntrusted(PromptEvent.self, from: line),
              event.v == Self.version else { return nil }
        self = event
    }

    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}

/// The prompts the detector has reported, by its events alone.
struct PromptTable: Sendable {
    /// Past it new prompts are left out: a screen never holds this many.
    static let maxPrompts = 256

    struct Prompt: Sendable, Equatable {
        var id: String
        var kind: PromptKind
        var permission: PromptPermission?
        var firstSeenAt: Date
        var accessing: PromptEvent.Process?
        var responsible: PromptEvent.Process?
        var facts: PromptFacts?
    }

    enum Watcher: Sendable, Equatable {
        /// Started, no `ready` yet.
        case starting
        case ready(complete: Bool)
        /// It can't list windows, or it isn't running.
        case blind
    }

    private(set) var prompts: [String: Prompt] = [:]
    var watcher = Watcher.starting
    /// Listed since the last `ready`, and not marked as uncheckable since: what the next complete
    /// `ready` leaves. The detector lists every open prompt again before each one.
    private var listed: Set<String> = []

    mutating func begin() {
        watcher = .starting
        listed = []
    }

    mutating func setFacts(_ facts: PromptFacts, of id: String) { prompts[id]?.facts = facts }

    /// The prompt whose programs are to be looked up now, if any.
    mutating func apply(_ event: PromptEvent, now: Date) -> Prompt? {
        switch PromptEvent.Kind(rawValue: event.event) {
        case .appeared:
            guard let id = event.id, PromptsService.isValidID(id), prompts[id] != nil || prompts.count < Self.maxPrompts else { return nil }
            listed.insert(id)
            let seen = PromptEvent.date(event.firstSeen) ?? PromptEvent.date(event.time) ?? now
            let isNew = prompts[id] == nil
            var prompt = prompts[id] ?? Prompt(id: id, kind: .privacy, firstSeenAt: seen)
            prompt.firstSeenAt = min(prompt.firstSeenAt, seen)
            return merge(event, into: &prompt) || isNew ? prompt : nil
        case .updated:
            guard let id = event.id, var prompt = prompts[id] else { return nil }
            if event.state == "unknown" { listed.remove(id) }
            return merge(event, into: &prompt) ? prompt : nil
        case .cleared:
            if let id = event.id {
                prompts[id] = nil
                listed.remove(id)
            }
        case .ready:
            let complete = event.complete ?? true
            if complete { prompts = prompts.filter { listed.contains($0.key) } }
            listed = []
            watcher = .ready(complete: complete)
        case .blind:
            listed = []
            watcher = .blind
        case nil:
            break
        }
        return nil
    }

    /// Takes what `event` knows and keeps the rest; true when a program changed.
    private mutating func merge(_ event: PromptEvent, into prompt: inout Prompt) -> Bool {
        if let kind = event.kind, PromptsService.isValidID(kind) { prompt.kind = PromptKind(rawOrUnknown: kind) }
        if let permission = event.permission, PromptsService.isValidID(permission) { prompt.permission = PromptPermission(rawValue: permission) }
        let before = (prompt.accessing, prompt.responsible)
        prompt.accessing = event.accessing ?? prompt.accessing
        prompt.responsible = event.responsible ?? prompt.responsible
        prompts[prompt.id] = prompt
        return before != (prompt.accessing, prompt.responsible)
    }
}
