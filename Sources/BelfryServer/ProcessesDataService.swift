// ProcessesDataService.swift

import BelfryProtocol
import BelfrySystem
import Foundation
import os

/// `processes/1` (see `ProcessesService`): the `list` topic, one shared producer for the server
/// user's process table, sampled in-process by a `ProcessReader`. Offered only to controlOwn:
/// observers get host aggregates and no process list.
public final class ProcessesDataService: DataService {
    public let name = DataServiceName.processes
    public let version = ProcessesService.version
    private let meter: ProcessMeter
    private let now: @Sendable () -> Date

    public init(reader: any ProcessReader, limit: Int = ProcessesService.maxListCount,
                now: @escaping @Sendable () -> Date = { Date() }) {
        meter = ProcessMeter(reader: reader, limit: limit)
        self.now = now
    }

    public func subscribe(_ open: DataOpen, for caller: Caller) async throws(DataError) -> DataSubscriptionPlan {
        guard open.topic == ProcessesService.listTopic else {
            throw DataError(code: .unknownRequest, message: "processes/1 topics: list")
        }
        let params: ProcessListParams
        do {
            params = try (open.params ?? .object([:])).decode(ProcessListParams.self)
        } catch {
            throw DataError(code: .badParams, message: "params are {interval}")
        }
        let interval = params.interval ?? ProcessesService.defaultIntervalSeconds
        guard ProcessesService.intervalRange.contains(interval) else {
            throw DataError(code: .badParams, message: "interval must be 1 to 60 seconds")
        }
        let meter = self.meter
        let now = self.now
        return DataSubscriptionPlan(opened: DataOpened(service: name, version: version, groups: meter.groups),
                                    source: "processes", interval: .milliseconds(Int((interval * 1000).rounded()))) {
            do {
                return try BelfryJSON.encoder().encode(try meter.sample(at: now()))
            } catch {
                Self.logger.error("processes/1 sample failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
    }

    static var logger: Logger { BelfryLogging.logger("Data") }
}
