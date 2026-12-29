// LocalAdmin.swift

import Foundation

/// The local tier's pairing and device routes (issue 0024), for `belfry pair` and `belfry
/// devices`. The server's user opens pairing and sees the PIN here, so every route but
/// `GET devices`, `GET limits` and `GET prompts` is an admin route: refused (409) unless the request names
/// `BelfryLocalAdmin.client` in `Belfry-Client`, carries no `Belfry-Secret`, and comes from a
/// process that doesn't descend from a running `agent` terminal of this server (checked by the
/// socket peer's pid).
public enum BelfryLocalAdmin {
    /// The `Belfry-Client` of admin requests. The CLI sends it only when stdin and stdout are a
    /// terminal; the server never accepts it from an agent's process tree.
    public static let client = "belfry-admin"
    /// The longest a `wait` read of the pairing state is held before it answers anyway.
    public static let maxWaitSeconds = 30
    public static let windowSeconds = 10...600

    /// GET `LocalPairingState`. `?wait=1&known=<waitKnown>` holds the answer until the window
    /// closes or its PIN pairing is no longer `known` (at most `maxWaitSeconds`).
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
    /// passkey the way a pairing PIN grants a device.
    public static let webSetupCode = "/v1/local/admin/web/setup-code"
    /// POST → `LocalWebSetupCode`: replaces the code with a new one (after it was used or locked).
    public static let webSetupCodeNew = "/v1/local/admin/web/setup-code/new"

    /// GET → `LocalTerminalLimits`, not an admin route. PUT `LocalTerminalLimitsRequest` →
    /// `LocalTerminalLimits`, an admin route (issue 0171): changes running terminals per creator
    /// on the running host and keeps it across restarts; 400 `invalid_request` outside
    /// `activePerCreatorMin...activePerCreatorMax`. A lower value never ends running terminals.
    public static let limits = "/v1/local/limits"
    /// `LocalPromptAlerts` (issue 0278); `PUT` takes a `LocalPromptAlertsRequest`.
    public static let prompts = "/v1/local/prompts"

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
    /// The PIN pairing under way, if any.
    public var pin: LocalPINPairing?

    public init(open: Bool, expiresAt: Date? = nil, pin: LocalPINPairing? = nil) {
        self.open = open
        self.expiresAt = expiresAt
        self.pin = pin
    }

    /// Prefixes the PIN entry in a wait's `known` list.
    public static let pinKnownPrefix = "pin:"

    /// What to pass as `known` to wait for any change: a PIN issued or replaced, a failed try, the
    /// pairing ending, or the window closing.
    public var waitKnown: [String] {
        [Self.pinKnownPrefix + (pin?.waitToken ?? "")]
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
    public enum State: BelfryOpenEnum {
        case available
        /// A passkey was added with it.
        case used
        /// Too many wrong tries.
        case locked
        /// A state this build doesn't know, from a newer host.
        case unknown(String)

        public static let allCases: [State] = [.available, .used, .locked]

        public var rawValue: String {
            switch self {
            case .available: "available"
            case .used: "used"
            case .locked: "locked"
            case .unknown(let value): value
            }
        }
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

/// Whether the server reports permission prompts to clients (`prompts/1`, issue 0278).
public struct LocalPromptAlerts: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var watcher: PromptWatcherState

    public init(enabled: Bool, watcher: PromptWatcherState) {
        self.enabled = enabled
        self.watcher = watcher
    }
}

public struct LocalPromptAlertsRequest: Codable, Sendable, Equatable {
    public var enabled: Bool

    public init(enabled: Bool) { self.enabled = enabled }
}

/// The terminal limits the server's user can change (issue 0171), and their bounds.
public struct LocalTerminalLimits: Codable, Sendable, Equatable {
    /// Running terminals per creator (a paired device, a local client, the browser).
    public var activePerCreator: Int
    public var activePerCreatorDefault: Int
    public var activePerCreatorMin: Int
    /// The server-wide limit.
    public var activePerCreatorMax: Int
    public var agentPerCreator: Int
    public var activeServer: Int

    public init(activePerCreator: Int, activePerCreatorDefault: Int, activePerCreatorMin: Int, activePerCreatorMax: Int,
                agentPerCreator: Int, activeServer: Int) {
        self.activePerCreator = activePerCreator
        self.activePerCreatorDefault = activePerCreatorDefault
        self.activePerCreatorMin = activePerCreatorMin
        self.activePerCreatorMax = activePerCreatorMax
        self.agentPerCreator = agentPerCreator
        self.activeServer = activeServer
    }
}

public struct LocalTerminalLimitsRequest: Codable, Sendable, Equatable {
    /// Nil keeps the current value.
    public var activePerCreator: Int?

    public init(activePerCreator: Int? = nil) {
        self.activePerCreator = activePerCreator
    }
}
