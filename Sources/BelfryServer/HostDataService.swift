// HostDataService.swift

import BelfryProtocol
import BelfrySystem
import Foundation
#if canImport(os)
import os
#endif

/// `host/1` (see `HostService`): one shared producer for the whole host, sampled in-process by a
/// `HostReader`. Offered to controlOwn and to observers, since a snapshot holds only host-wide
/// aggregates.
public final class HostDataService: DataService {
    public let name = DataServiceName.host
    public let version = HostService.version
    private let meter: HostMeter
    private let now: @Sendable () -> Date

    public init(reader: any HostReader, now: @escaping @Sendable () -> Date = { Date() }) {
        meter = HostMeter(reader: reader)
        self.now = now
    }

    public var features: [String] {
        meter.groups.contains(HostService.Group.thermalSensors) ? [ServerCapability.hostThermalSensors] : []
    }

    public func isOffered(to caller: Caller) -> Bool {
        !caller.permissions.isDisjoint(with: [.controlOwn, .observeOthers, .observeLocal])
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == HostService.topic else { throw DataError(code: .unknownRequest, message: "host/1 has one topic: metrics") }
        let params: HostParams
        do {
            params = try (open.params ?? .object([:])).decode(HostParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {interval}")
        }
        let interval = params.interval ?? HostService.defaultIntervalSeconds
        guard HostService.intervalRange.contains(interval) else {
            throw DataError(code: .badParams, message: "interval must be 1 to 60 seconds")
        }
        let meter = self.meter
        let now = self.now
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version, groups: meter.groups), source: "host",
                                    interval: .milliseconds(Int((interval * 1000).rounded()))) {
            do {
                return try BelfryJSON.encoder().encode(try meter.sample(at: now()))
            } catch {
                Self.logger.error("host/1 sample failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}
