// VolumesDataService.swift

import BelfryProtocol
import BelfrySystem
import Foundation
#if canImport(os)
import os
#endif

/// `volumes/1` (see `VolumesService`): one shared producer for the whole host, sampled through a
/// `VolumeReader`. Offered as `host/1` is. Paths, names and servers are the user's: never logged.
public final class VolumesDataService: DataService {
    public let name = DataServiceName.volumes
    public let version = VolumesService.version
    private let meter: VolumeMeter
    private let now: @Sendable () -> Date

    public convenience init(reader: any VolumeReader) {
        self.init(meter: VolumeMeter(reader: reader))
    }

    init(meter: VolumeMeter, now: @escaping @Sendable () -> Date = { Date() }) {
        self.meter = meter
        self.now = now
    }

    public func isOffered(to caller: Caller) -> Bool {
        !caller.permissions.isDisjoint(with: [.controlOwn, .observeOthers, .observeLocal])
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == VolumesService.topic else {
            throw DataError(code: .unknownRequest, message: "volumes/1 has one topic: volumes")
        }
        let params: VolumesParams
        do {
            params = try (open.params ?? .object([:])).decode(VolumesParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {interval}")
        }
        let interval = params.interval ?? VolumesService.defaultIntervalSeconds
        guard VolumesService.intervalRange.contains(interval) else {
            throw DataError(code: .badParams, message: "interval must be 5 to 60 seconds")
        }
        let meter = self.meter
        let now = self.now
        var plan = DataSubscriptionPlan(opened: DataOpened(service: name, version: version, groups: meter.groups), source: "volumes",
                                        interval: .milliseconds(Int((interval * 1000).rounded()))) {
            do {
                return try BelfryJSON.encoder().encode(try await meter.sample(at: now()))
            } catch {
                Self.logger.error("volumes/1 sample failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
        plan.nudges = { meter.changes() }
        return plan
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}
