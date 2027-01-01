// PromptsDataService.swift

import BelfryProtocol
import Foundation
import Synchronization

/// `prompts/1` (see `PromptsService`), for devices with `controlOwn`. Names and terminal ids are
/// never logged.
public final class PromptsDataService: DataService {
    public let name = DataServiceName.prompts
    public let version = PromptsService.version
    private let watch: PromptWatch
    private let terminals: any PTYProvider
    static let interval = Duration.seconds(1)

    public init(watch: PromptWatch, terminals: any PTYProvider) {
        self.watch = watch
        self.terminals = terminals
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == PromptsService.topic else {
            throw DataError(code: .unknownRequest, message: "prompts/1 has one topic: prompts")
        }
        if let params = open.params, params != .null, params != .object([:]) {
            throw DataError(code: .badParams, message: "prompts takes no params")
        }
        let last = LastSent()
        let changes = DataChangesPlan(changes: { [watch] in await watch.changes() }) { reason in
            let snapshot = await self.snapshot(for: caller)
            var comparable = snapshot
            comparable.asOf = .distantPast
            let differs = last.snapshot.withLock { sent in
                defer { sent = comparable }
                return sent != comparable
            }
            return reason == .changed && !differs ? nil : try BelfryJSON.encoder().encode(snapshot)
        }
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), interval: Self.interval, changes: changes)
    }

    public func stop() async { await watch.stop() }

    private final class LastSent: Sendable {
        let snapshot = Mutex<PromptsSnapshot?>(nil)
    }

    func snapshot(for caller: Caller, asOf: Date = Date()) async -> PromptsSnapshot {
        var (prompts, watcher, complete, reason) = await watch.current()
        let omitted = prompts.count - PromptsService.maxPrompts
        prompts = Array(prompts.prefix(PromptsService.maxPrompts))
        if prompts.contains(where: { $0.terminalID != nil }) {
            let visible = Set(await terminals.terminals().filter { caller.canSee($0) }.map(\.id))
            for index in prompts.indices where !(prompts[index].terminalID.map(visible.contains) ?? true) { prompts[index].terminalID = nil }
        }
        return PromptsSnapshot(prompts: prompts, omitted: omitted > 0 ? omitted : nil, asOf: asOf, watcher: watcher,
                               complete: complete ? nil : false, reason: reason)
    }
}
