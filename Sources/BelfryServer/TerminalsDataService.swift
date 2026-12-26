// TerminalsDataService.swift

import BelfryProtocol
import Foundation

/// `terminals/1` (see `TerminalsService`) over a provider that reports its changes.
public final class TerminalsDataService: DataService {
    public let name = DataServiceName.terminals
    public let version = TerminalsService.version
    private let provider: any PTYProvider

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
            throw DataError(code: .badParams, message: "params are {interval}")
        }
        let interval = params.interval ?? TerminalsService.defaultIntervalSeconds
        guard TerminalsService.intervalRange.contains(interval) else {
            throw DataError(code: .badParams, message: "interval must be 1 to 60 seconds")
        }
        // Subscribers to a source share its first one's list, so a source is one device's view: the
        // permissions keep a subscription opened as they change from sharing the older view.
        let source = ([caller.device.pin.hex] + caller.permissions.names).joined(separator: " ")
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version), source: source,
                                    interval: .milliseconds(Int((interval * 1000).rounded()))) { [provider] in
            Self.updates(of: provider, for: caller)
        }
    }

    static func updates(of provider: any PTYProvider, for caller: Caller) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            var sent: [TerminalInfo]?
            for await _ in await provider.terminalChanges() {
                let terminals = await provider.terminals().filter { caller.canSee($0) }
                if let sent, !Self.differ(sent, terminals) { continue }
                do {
                    continuation.yield(try BelfryJSON.encoder().encode(TerminalsSnapshot(terminals: terminals)))
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                sent = terminals
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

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
