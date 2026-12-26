// CloseCodes.swift

import Foundation

/// The WebSocket close codes a Belfry server ends `/v1/stream` and `/v1/connect` with. Match on
/// the code, not the reason text. 4000-4999 are left to applications by RFC 6455; Belfry's own
/// codes live there.
public enum BelfryCloseCode {
    /// A normal close.
    public static let normal = 1000
    /// Final: the device isn't paired or was unpaired, the account owner changed or was removed,
    /// or what it asked for isn't permitted. Don't reconnect until that changes.
    public static let policy = 1008
    /// The server is restarting (a hand-off), a terminal stream's client fell behind, or a data
    /// connection was replaced by a newer one from the same device past `connectionsPerDevice`.
    /// Reconnect.
    public static let tryAgainLater = 1013
    /// The device's permissions changed and it is still paired. Reconnect now: the new connection
    /// is checked against the new permissions, and its `hello` lists the capabilities the device
    /// has now.
    public static let permissionsChanged = 4001
    /// `/v1/stream` with `ifUncontrolled=1`: another client (not this device or local client), or
    /// another named stream of this one that `stream`/`replaces` don't name (issue 0243),
    /// controls the terminal, so this one was not attached and the controller was left alone. Attach as an observer instead, or as
    /// a controller without the flag to take control.
    public static let controlled = 4002
    /// A local client released the terminal's controller (`BelfryLocalPaths.release`, `belfry
    /// disconnect`, issue 0143): the terminal keeps running. Don't reconnect.
    public static let detached = 4003
    /// Another client took control of a terminal that already had its most observers, so this
    /// controller was detached instead of demoted (issue 0154). The terminal keeps running; don't
    /// reconnect on your own.
    public static let displaced = 4004

    /// The close code and reason of a WebSocket close as URLSession reports it. URLSession has no
    /// case for codes it doesn't know (1013, 4001): it reports 1005 and puts the whole close
    /// payload, the two code bytes first, in the reason. The real code is read from there.
    public static func decode(code: Int, reason: Data?) -> (code: Int, reason: String) {
        var code = code
        var reason = reason ?? Data()
        if code == 1005, reason.count >= 2 {
            code = Int(reason[reason.startIndex]) << 8 | Int(reason[reason.startIndex + 1])
            reason = Data(reason.dropFirst(2))
        }
        return (code, String(decoding: reason, as: UTF8.self))
    }
}

/// The reason texts that go with `BelfryCloseCode`s, for people and logs.
public enum BelfryCloseReason {
    /// With `BelfryCloseCode.permissionsChanged`.
    public static let permissionsChanged = "device permissions changed"
    /// With `BelfryCloseCode.policy`: the connecting device isn't paired.
    public static let notPaired = "not permitted: this device is not paired"
    /// With `BelfryCloseCode.policy`: the connection carried no client key the server could read.
    public static let notIdentified = "not permitted: the server can't identify this device"
    /// With `BelfryCloseCode.policy`.
    public static let deviceUnpaired = "device unpaired"
    /// With `BelfryCloseCode.policy`.
    public static let ownerChanged = "account owner changed"
    /// With `BelfryCloseCode.policy`.
    public static let ownerRemoved = "account owner removed"
    /// With `BelfryCloseCode.tryAgainLater`.
    public static let serverRestarting = "server restarting"
    /// With `BelfryCloseCode.tryAgainLater`: the device opened a data connection past
    /// `DataLimits.connectionsPerDevice`, so its oldest one (most likely one the network cut) was
    /// closed to make room.
    public static let replacedByNewerConnection = "replaced by a newer data connection from this device"
    /// With `BelfryCloseCode.controlled`.
    public static let controlled = "controlled"
    /// With `BelfryCloseCode.detached`.
    public static let detached = "detached"
    /// With `BelfryCloseCode.displaced`.
    public static let displaced = "control taken; the terminal has no room for another observer"
}
