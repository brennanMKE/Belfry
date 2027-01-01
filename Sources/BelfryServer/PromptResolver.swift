// PromptResolver.swift

import BelfryProtocol
import BelfrySystem
import Foundation

/// What Belfry found out about a prompt's programs.
struct PromptFacts: Sendable, Equatable {
    var origin: PromptOrigin
    var source: PromptSource?
    var terminalID: String?
    var programName: String?
    var appName: String?
}

/// Decides where a prompt comes from (issue 0278). The event's names are claims: only processes
/// (PID and start time), the kernel's parent chain and the kernel's word on a signature count.
struct PromptResolver: Sendable {
    var ownPID: Int32
    var facts: @Sendable (Int32) -> ProcessFacts?
    var signer: @Sendable (Int32) -> ProgramSigner?
    var hasTerminal: @Sendable (Int32) -> Bool?
    var terminals: @Sendable () async -> [TerminalInfo]

    init(ownPID: Int32 = ProcessInfo.processInfo.processIdentifier,
         facts: @escaping @Sendable (Int32) -> ProcessFacts? = { ProcessAncestry.facts(of: $0) },
         signer: @escaping @Sendable (Int32) -> ProgramSigner? = { ProgramSigner.of($0) },
         hasTerminal: @escaping @Sendable (Int32) -> Bool? = { ProgramSigner.hasTerminal($0) },
         terminals: @escaping @Sendable () async -> [TerminalInfo]) {
        self.ownPID = ownPID
        self.facts = facts
        self.signer = signer
        self.hasTerminal = hasTerminal
        self.terminals = terminals
    }

    func resolve(accessing: PromptEvent.Process?, responsible: PromptEvent.Process?) async -> PromptFacts {
        let program = accessing.flatMap { Self.name($0.name) }
        let own = facts(ownPID).map { PromptEvent.Program(pid: ownPID, start: $0.startTime) }
        let chain = accessing.map(chain(of:)) ?? []
        if let terminal = await terminal(of: accessing, chain: chain) {
            return PromptFacts(origin: .thisServer, source: .terminal, terminalID: terminal, programName: program)
        }
        if let own, let index = chain.firstIndex(of: own) {
            return PromptFacts(origin: .thisServer, source: source(chain, own: index), programName: program)
        }
        guard let responsible, let pid = responsible.pid, let start = responsible.start else {
            // Without even a PID the name is all there will be. It stays a claim.
            let app = responsible.flatMap { $0.pid == nil ? Self.name($0.name) : nil }
            return PromptFacts(origin: .notKnown, programName: program, appName: app)
        }
        if let own, own.pid == pid, own.start == start { return PromptFacts(origin: .thisServer, programName: program) }
        // Read before and after, so that a reused PID can't lend its signature.
        guard facts(pid)?.startTime == start, let signer = signer(pid),
              facts(pid)?.startTime == start else { return PromptFacts(origin: .notKnown, programName: program) }
        switch signer {
        case .belfry: return PromptFacts(origin: .otherBelfry, programName: program)
        case .batty: return PromptFacts(origin: .batty, programName: program)
        case .other: return PromptFacts(origin: .otherApp, programName: program, appName: Self.name(responsible.name))
        }
    }

    /// The asking program and its parents up to launchd: from the event, and from the kernel above
    /// the first of them that still runs.
    private func chain(of accessing: PromptEvent.Process) -> [PromptEvent.Program] {
        guard let pid = accessing.pid, let start = accessing.start else { return [] }
        var claimed = [PromptEvent.Program(pid: pid, start: start)]
        for parent in (accessing.parents ?? []).prefix(64) {
            guard parent.pid > 1, parent.start <= claimed[claimed.count - 1].start else { break }
            claimed.append(parent)
        }
        guard let alive = claimed.firstIndex(where: { facts($0.pid)?.startTime == $0.start }), var current = facts(claimed[alive].pid) else {
            return claimed
        }
        var live = Array(claimed[...alive])
        while live.count < 128, current.parent > 1, let parent = facts(current.parent), parent.startTime <= current.startTime {
            live.append(.init(pid: parent.pid, start: parent.startTime))
            current = parent
        }
        // An orphan's live chain ends early; the detector may have seen it before.
        return live.count >= claimed.count ? live : claimed
    }

    private func terminal(of accessing: PromptEvent.Process?, chain: [PromptEvent.Program]) async -> String? {
        guard !chain.isEmpty else { return nil }
        for terminal in await terminals() where terminal.state == .running {
            guard let shellPID = terminal.pid, let shell = facts(shellPID),
                  shell.startTime <= UInt64(max(0, terminal.createdAt.timeIntervalSince1970 + LocalTier.shellStartSlack) * 1_000_000)
            else { continue }
            if chain.contains(.init(pid: shellPID, start: shell.startTime)) { return terminal.id }
            if let pid = accessing?.pid, let start = accessing?.start,
               ProcessAncestry.isPart(pid, startTime: start, ofShell: shellPID, facts: facts) { return terminal.id }
        }
        return nil
    }

    /// The server itself, or by its child: a terminal's shell has a controlling terminal, a command
    /// the server runs for itself has none.
    private func source(_ chain: [PromptEvent.Program], own index: Int) -> PromptSource? {
        guard index > 0 else { return .server }
        let child = chain[index - 1]
        guard facts(child.pid)?.startTime == child.start, let hasTerminal = hasTerminal(child.pid) else { return nil }
        return hasTerminal ? .terminal : .server
    }

    /// One line of at most `PromptsService.maxNameBytes`, or nil when nothing is left.
    static func name(_ text: String?) -> String? {
        guard let text else { return nil }
        var result = ""
        for character in DisplayText.oneLine(text).trimmingCharacters(in: .whitespaces) {
            guard result.utf8.count + character.utf8.count <= PromptsService.maxNameBytes else { break }
            result.append(character)
        }
        return result.isEmpty ? nil : result
    }
}
