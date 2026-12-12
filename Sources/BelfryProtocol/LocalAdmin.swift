// LocalAdmin.swift

import Foundation

/// The local tier's pairing and device routes (issue 0024), for `belfry pair` and `belfry
/// devices`. The server's user confirms pairings here, so every route but `GET devices` is an
/// admin route: refused (409) unless the request names `BelfryLocalAdmin.client` in
/// `Belfry-Client`, carries no `Belfry-Secret`, and comes from a process that doesn't descend
/// from a running `agent` terminal of this server (checked by the socket peer's pid).
public enum BelfryLocalAdmin {
    /// The `Belfry-Client` of admin requests. The CLI sends it only when stdin and stdout are a
    /// terminal; the server never accepts it from an agent's process tree.
    public static let client = "belfry-admin"
    /// The longest a `wait` read of the pairing state is held before it answers anyway.
    public static let maxWaitSeconds = 30
    public static let windowSeconds = 10...600

    /// GET `LocalPairingState`. `?wait=1&known=id,id` holds the answer until the window closes or
    /// its waiting requests are no longer `known` (at most `maxWaitSeconds`).
    public static let pairing = "/v1/local/pairing"
    /// POST `LocalPairingOpenRequest` → `LocalPairingState`: opens (or restarts) the window.
    public static let pairingOpen = "/v1/local/pairing/open"
    /// POST → 204.
    public static let pairingClose = "/v1/local/pairing/close"
    /// GET → `[LocalDevice]`. Not an admin route.
    public static let devices = "/v1/local/devices"

    /// POST `LocalHandoffRequest` → 202 `LocalHandoffResponse` (issue 0025): the host checks the
    /// binary (`--handoff-check`), answers, then ends every stream with "server restarting" and
    /// execs it in place with the same pid, keeping every terminal. 409 when the binary can't
    /// adopt this host's state, a hand-off is already under way, or the server can't hand off.
    public static let handoff = "/v1/local/admin/handoff"

    /// GET → `LocalWebSetupCode` (issue 0035): the web UI's one-time setup code for adding a
    /// passkey without one, and whether any passkey exists. Admin, like pairing: the code grants a
    /// passkey the way a confirmed pairing grants a device.
    public static let webSetupCode = "/v1/local/admin/web/setup-code"
    /// POST → `LocalWebSetupCode`: replaces the code with a new one (after it was used or locked).
    public static let webSetupCodeNew = "/v1/local/admin/web/setup-code/new"

    /// POST → `LocalPairingConfirmResponse`.
    public static func confirm(_ id: String) -> String { "\(pairing)/\(id)/confirm" }
    /// POST → 204.
    public static func reject(_ id: String) -> String { "\(pairing)/\(id)/reject" }
    /// PUT `LocalDevicePermissionsRequest` → `LocalDevice`; DELETE on `device(_:)` unpairs (204).
    public static func permissions(_ keyHash: String) -> String { "\(device(keyHash))/permissions" }
    public static func device(_ keyHash: String) -> String { "\(devices)/\(keyHash)" }
}

public struct LocalPairingOpenRequest: Codable, Sendable, Equatable {
    /// Nil is the server's default (120 s); else within `BelfryLocalAdmin.windowSeconds`.
    public var seconds: Int?

    public init(seconds: Int? = nil) {
        self.seconds = seconds
    }
}

/// A pairing whose code both screens show, waiting for the server's user.
public struct LocalPairingRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var deviceName: String
    public var keyHash: String
    /// Shown to the person to compare with the other screen; never logged.
    public var code: String

    public init(id: String, deviceName: String, keyHash: String, code: String) {
        self.id = id
        self.deviceName = deviceName
        self.keyHash = keyHash
        self.code = code
    }
}

/// A device pairing by PIN (issue 0101): show `pin` large so the person can type it on the device.
public struct LocalPINPairing: Codable, Sendable, Equatable, Identifiable {
    /// The pairing ID.
    public var id: String
    public var deviceName: String
    public var keyHash: String
    /// Four digits; shown to the person, never logged.
    public var pin: String
    public var triesLeft: Int
    /// PINs the window may still issue after this one.
    public var pinsLeft: Int

    public init(id: String, deviceName: String, keyHash: String, pin: String, triesLeft: Int, pinsLeft: Int) {
        self.id = id
        self.deviceName = deviceName
        self.keyHash = keyHash
        self.pin = pin
        self.triesLeft = triesLeft
        self.pinsLeft = pinsLeft
    }

    /// Changes with a new PIN or a failed try, never with the PIN's digits in it.
    public var waitToken: String { "\(id).\(pinsLeft).\(triesLeft)" }
}

public struct LocalPairingState: Codable, Sendable, Equatable {
    public var open: Bool
    public var expiresAt: Date?
    public var requests: [LocalPairingRequest]
    /// The PIN pairing under way, if any. Nil from servers before issue 0101.
    public var pin: LocalPINPairing?

    public init(open: Bool, expiresAt: Date? = nil, requests: [LocalPairingRequest] = [], pin: LocalPINPairing? = nil) {
        self.open = open
        self.expiresAt = expiresAt
        self.requests = requests
        self.pin = pin
    }

    /// Prefixes the PIN entry in a wait's `known` list; request ids are UUIDs, so never clash.
    public static let pinKnownPrefix = "pin:"

    /// What to pass as `known` to wait for any change: a request coming or going, a PIN issued
    /// or replaced, a failed try, or the window closing. Callers that pass only request ids (from
    /// before issue 0101) aren't woken by PIN changes.
    public var waitKnown: [String] {
        requests.map(\.id) + [Self.pinKnownPrefix + (pin?.waitToken ?? "")]
    }
}

public struct LocalDevice: Codable, Sendable, Equatable {
    public var name: String
    public var keyHash: String
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    /// `DevicePermissions` wire names.
    public var permissions: [String]

    public init(name: String, keyHash: String, pairedAt: Date, lastConnectedAt: Date? = nil, permissions: [String]) {
        self.name = name
        self.keyHash = keyHash
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.permissions = permissions
    }
}

/// `paired` is set once the other device's user has confirmed too; nil while that is awaited.
public struct LocalPairingConfirmResponse: Codable, Sendable, Equatable {
    public var paired: LocalDevice?

    public init(paired: LocalDevice?) {
        self.paired = paired
    }
}

/// The device's whole permission set, by wire name; an unknown name is refused (400).
public struct LocalDevicePermissionsRequest: Codable, Sendable, Equatable {
    public var permissions: [String]

    public init(permissions: [String]) {
        self.permissions = permissions
    }
}

public struct LocalHandoffRequest: Codable, Sendable, Equatable {
    /// An absolute path; nil is the host's own executable path (after an update, the new binary).
    public var executable: String?

    public init(executable: String? = nil) {
        self.executable = executable
    }
}

public struct LocalHandoffResponse: Codable, Sendable, Equatable {
    /// The host's pid, which the new image keeps.
    public var pid: Int32
    public var executable: String
    /// Running terminals handed over.
    public var running: Int
    /// When the current image started.
    public var startedAt: Date
    /// The status report's `handoffs` before this one; the new image reports one more.
    public var handoffs: Int

    public init(pid: Int32, executable: String, running: Int, startedAt: Date, handoffs: Int) {
        self.pid = pid
        self.executable = executable
        self.running = running
        self.startedAt = startedAt
        self.handoffs = handoffs
    }
}

/// The web UI's setup code (issue 0035). `code` is nil unless `state` is `available`.
public struct LocalWebSetupCode: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case available
        /// A passkey was added with it.
        case used
        /// Too many wrong tries.
        case locked
    }

    public var state: State
    /// `1234-5678`; shown to the person, never logged.
    public var code: String?
    public var passkeys: Int

    public init(state: State, code: String?, passkeys: Int) {
        self.state = state
        self.code = code
        self.passkeys = passkeys
    }
}
