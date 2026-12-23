// ProjectRunHuntTests.swift

import BelfryIdentity
import BelfryProtocol
@testable import BelfryServer
import Foundation
import Testing

/// Bug hunt 2026-12, area 6 (stores): running Projects.
@Suite(.timeLimit(.minutes(1))) struct ProjectRunHuntTests {
    static let batty = ClientIdentity.local("batty")
    let local = RunCaller.local(ProjectRunHuntTests.batty)
    let projectID = UUID().uuidString
    let tabs = [BelfryProject.Tab(title: "Server"), BelfryProject.Tab(title: "Shell")]

    var inline: RunDefinition { RunDefinition(inline: BelfryProject(id: projectID, name: "Belfry", folder: "~", tabs: tabs).json) }

    func refusal(_ body: () async throws -> some Any) async -> RunRefusal? {
        do {
            _ = try await body()
            return nil
        } catch let error as RunStoreError {
            return error.refusal.body
        } catch {
            Issue.record("unexpected \(error)")
            return nil
        }
    }

    /// Issue 0220.
    @Test func aMemberForgottenDuringAnEndIsNotRunningNotRefused() async throws {
        let inner = EchoProvider(), gate = ProviderGate()
        let runs = try RunStore(url: nil, provider: GatedProvider(inner: inner, gate: gate), limiter: TerminalLimiter())
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        let first = try #require(run.slots[0].terminal)
        await gate.arm(.terminate)
        let ending = Task { try await runs.end(projectID, membersRevision: 1, for: local) }
        await gate.arrival()
        try await inner.terminate(first, by: Self.batty)
        try await inner.forget(first, by: Self.batty)
        await gate.open()
        let ended = try await ending.value
        #expect(ended.state == .ended && ended.remaining.isEmpty)
        #expect(ended.results.first { $0.terminal == first }?.outcome == RunEndResult.notRunning)
        #expect(try await runs.status(projectID, for: local).state == .ended)
    }

    /// Issue 0221.
    @Test func aCreateNamingARunThatEndedByItselfIsRefused() async throws {
        let provider = EchoProvider()
        let runs = try RunStore(url: nil, provider: provider, limiter: TerminalLimiter())
        let tier = LocalTier(provider: provider, runs: runs)
        let run = try await runs.start(projectID, RunStartRequest(definition: inline, commands: false), for: local).run
        for id in run.slots.compactMap(\.terminal) { try await provider.terminate(id, by: Self.batty) }
        #expect(try await runs.status(projectID, for: local).state == .ended)
        let refused = await refusal {
            try await tier.create(CreateTerminalRequest(labels: [ProjectRuns.runLabel: run.id], purpose: .interactive), for: Self.batty)
        }
        #expect(refused?.reason == RunRefusal.Reason.notRunning)
        let status = try await runs.status(projectID, for: local)
        #expect(status.state == .ended && status.membersRevision == 1 && status.slots.count == 2)
        #expect(await provider.terminals().filter { $0.state == .running }.isEmpty)
    }
}
