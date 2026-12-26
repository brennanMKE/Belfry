// TerminalsService.swift

import Foundation

/// `terminals/1` (issues 0259 and 0261): the terminal list, pushed. Open `{service: "terminals",
/// version: 1, topic: "list"}` (`TerminalsListParams`, optional) for `TerminalsSnapshot`s: one at
/// once with every terminal the device may see, as `GET /v1/terminals` lists them, then one after
/// each change (newest wins). After a quiet spell a change is sent at once; while they keep coming,
/// one snapshot per `interval` seconds.
///
/// A change is a terminal starting, ending, being forgotten or evicted, or any field of its
/// `TerminalInfo` changing other than `lastOutputAt` and `lastInputAt`: those move with every byte,
/// so they push nothing on their own unless `activityInterval` asks for it. Every snapshot is read
/// when it is sent, so the times in it are as of `asOf`; that includes the one after a resume.
///
/// A snapshot is the whole list: a terminal missing from it is gone, or hidden from the device.
/// Offered to devices with controlOwn, observeOthers or observeLocal. When a device's permissions
/// change what it may see, its data connections close with `BelfryCloseCode.permissionsChanged`.
public enum TerminalsService {
    public static let version = 1
    /// `TerminalsListParams`, `TerminalsSnapshot`; request `read`.
    public static let topic = "list"
    /// A request on `list`, no params: answers a `TerminalsSnapshot` read after the request arrived.
    /// Snapshots with a lower `revision` were read earlier, so a client that has just created or
    /// forgotten a terminal can drop them.
    public static let read = "read"

    public static var open: DataOpen { DataOpen(service: DataServiceName.terminals, version: version, topic: topic) }

    /// Seconds between snapshots, at least, when `TerminalsListParams.interval` is absent.
    public static let defaultIntervalSeconds: Double = 2
    public static let intervalRange: ClosedRange<Double> = 1...60
    public static let activityIntervalRange: ClosedRange<Double> = 10...3600
}

public struct TerminalsListParams: Codable, Sendable, Equatable {
    /// At least this many seconds between snapshots, 1 to 60 (default 2). A program that animates
    /// its title changes the list about once a second, so a client that can wait should.
    public var interval: Double?
    /// Also send a snapshot when only `lastOutputAt` or `lastInputAt` changed, this many seconds
    /// after the last one, 10 to 3600. Absent: those changes alone send nothing.
    public var activityInterval: Double?

    public init(interval: Double? = nil, activityInterval: Double? = nil) {
        self.interval = interval
        self.activityInterval = activityInterval
    }
}

public struct TerminalsSnapshot: Codable, Sendable, Equatable {
    public var terminals: [TerminalInfo]
    /// The server's time just before it read the list, on the clock that gives `createdAt`,
    /// `lastOutputAt` and `endedAt`. Whole seconds.
    public var asOf: Date
    /// Orders the server's reads within a connection's `epoch`: a higher one was started later.
    /// Increasing, with gaps, across every subscription and connection.
    public var revision: UInt64

    public init(terminals: [TerminalInfo], asOf: Date, revision: UInt64) {
        self.terminals = terminals
        self.asOf = asOf
        self.revision = revision
    }
}
