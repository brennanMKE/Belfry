// TerminalsDataService.swift

import BelfryProtocol
import Foundation
import Synchronization

/// `terminals/1` (see `TerminalsService`) over a provider that reports its changes.
public final class TerminalsDataService: DataService {
    public let name = DataServiceName.terminals
    public let version = TerminalsService.version
    private let provider: any PTYProvider
    private let reads = Mutex<UInt64>(0)

    /// Nil when `provider` doesn't report changes: clients then poll `GET /v1/terminals`.
    public init?(provider: any PTYProvider) {
        guard provider.reportsTerminalChanges else { return nil }
        self.provider = provider
    }

    public func isOffered(to caller: Caller) -> Bool {
        !caller.permissions.isDisjoint(with: [.controlOwn, .observeOthers, .observeLocal])
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == TerminalsService.topic else {
            throw DataError(code: .unknownRequest, message: "terminals/1 has one topic: list")
        }
        let params: TerminalsListParams
        do {
            params = try (open.params ?? .object([:])).decode(TerminalsListParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {interval, activityInterval}")
        }
        let interval = params.interval ?? TerminalsService.defaultIntervalSeconds
        guard TerminalsService.intervalRange.contains(interval) else {
            throw DataError(code: .badParams, message: "interval must be 1 to 60 seconds")
        }
        if let activity = params.activityInterval, !TerminalsService.activityIntervalRange.contains(activity) {
            throw DataError(code: .badParams, message: "activityInterval must be 10 to 3600 seconds")
        }
        let sent = LastSent()
        let changes = DataChangesPlan(changes: { [provider] in await provider.terminalChanges() },
                                      refreshInterval: params.activityInterval.map(Self.duration)) { reason in
            let snapshot = await self.snapshot(for: caller)
            let last = sent.terminals.withLock { $0 }
            let sends = switch reason {
            case .fresh: true
            case .changed: last.map { Self.differ($0, snapshot.terminals) } ?? true
            case .refresh: last != snapshot.terminals
            }
            guard sends else { return nil }
            sent.terminals.withLock { $0 = snapshot.terminals }
            return try BelfryJSON.encoder().encode(snapshot)
        }
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), interval: Self.duration(interval), changes: changes)
    }

    public func request(_ request: DataRequest, on open: DataOpen, for caller: Caller) async throws(DataError) -> JSONValue {
        guard request.name == TerminalsService.read else {
            throw DataError(code: .unknownRequest, message: "terminals/1 has one request: read")
        }
        do {
            return try JSONValue(encoding: await snapshot(for: caller))
        } catch {
            throw DataError(code: .failed)
        }
    }

    private final class LastSent: Sendable {
        let terminals = Mutex<[TerminalInfo]?>(nil)
    }

    /// The revision and time are taken first: whatever happened before them is in the list.
    private func snapshot(for caller: Caller) async -> TerminalsSnapshot {
        let revision = reads.withLock { $0 += 1; return $0 }
        let asOf = Date()
        return TerminalsSnapshot(terminals: await provider.terminals().filter { caller.canSee($0) }, asOf: asOf, revision: revision)
    }

    private static func duration(_ seconds: Double) -> Duration { .milliseconds(Int((seconds * 1000).rounded())) }

    /// Whether anything but activity times changed.
    static func differ(_ old: [TerminalInfo], _ new: [TerminalInfo]) -> Bool {
        old.map(withoutActivity) != new.map(withoutActivity)
    }

    private static func withoutActivity(_ info: TerminalInfo) -> TerminalInfo {
        var info = info
        info.lastOutputAt = nil
        info.lastInputAt = nil
        return info
    }
}
