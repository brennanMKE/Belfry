// TerminalsService.swift

import Foundation

/// `terminals/1` (issue 0259): the terminal list, pushed. Open `{service: "terminals", version: 1,
/// topic: "list"}` (`TerminalsListParams`, optional) for `TerminalsSnapshot`s: one at once with every terminal the device
/// may see, as `GET /v1/terminals` lists them, then one after each change (newest wins). After a quiet
/// spell a change is sent at once; while they keep coming, one snapshot per `interval` seconds.
///
/// A change is a terminal starting, ending, being forgotten or evicted, or any field of its
/// `TerminalInfo` changing other than `lastOutputAt` and `lastInputAt`: those move with every byte,
/// so they push nothing on their own and are as of the snapshot that carries them.
///
/// A snapshot is the whole list: a terminal missing from it is gone, or hidden from the device.
/// Offered to devices with controlOwn, observeOthers or observeLocal. When a device's permissions
/// change what it may see, its data connections close with `BelfryCloseCode.permissionsChanged`.
public enum TerminalsService {
    public static let version = 1
    /// `TerminalsListParams`, `TerminalsSnapshot`; no requests.
    public static let topic = "list"

    /// Seconds between snapshots, at least, when `TerminalsListParams.interval` is absent.
    public static let defaultIntervalSeconds: Double = 1
    public static let intervalRange: ClosedRange<Double> = 1...60
}

public struct TerminalsListParams: Codable, Sendable, Equatable {
    /// At least this many seconds between snapshots, 1 to 60 (default 1). A program that animates
    /// its title changes the list about once a second, so a client that can wait should.
    public var interval: Double?

    public init(interval: Double? = nil) {
        self.interval = interval
    }
}

public struct TerminalsSnapshot: Codable, Sendable, Equatable {
    public var terminals: [TerminalInfo]

    public init(terminals: [TerminalInfo]) {
        self.terminals = terminals
    }
}
