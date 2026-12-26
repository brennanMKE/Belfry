// Status.swift

import Foundation

/// This build of Belfry's version, reported by `GET /v1/local/status` and `belfry status`.
public enum BelfryVersion {
    public static let string = "0.4.5"
}

/// What a running host serves, for debugging: `GET /v1/local/status` on the local tier. Names,
/// counts, ports and key-pin prefixes only; never a secret, code, token or terminal I/O.
public struct BelfryStatusReport: Codable, Sendable, Equatable {
    public struct Ports: Codable, Sendable, Equatable {
        /// The browser UI's loopback port; nil when not served.
        public var web: UInt16?
        /// The HTTPS port Tailscale Serve is expected on; nil with `--local-only`.
        public var tailnet: UInt16?
        /// The paired-device API (mutual TLS); nil when off.
        public var api: UInt16?
        public var socket: String

        public init(web: UInt16?, tailnet: UInt16?, api: UInt16?, socket: String) {
            self.web = web
            self.tailnet = tailnet
            self.api = api
            self.socket = socket
        }
    }

    public struct Key: Codable, Sendable, Equatable {
        public var pinPrefix: String
        /// `secureEnclave` or `software`.
        public var protection: String
        /// The server's full public-key hash, hex: the value pairing reports as `serverKeyHash`.
        /// Nil from servers older than this field.
        public var keyHash: String?

        public init(pinPrefix: String, protection: String, keyHash: String? = nil) {
            self.pinPrefix = pinPrefix
            self.protection = protection
            self.keyHash = keyHash
        }
    }

    public struct Terminals: Codable, Sendable, Equatable {
        public var running: Int
        public var ended: Int
        /// Running terminals by `TerminalPurpose` raw value.
        public var runningByPurpose: [String: Int]

        public init(running: Int, ended: Int, runningByPurpose: [String: Int]) {
            self.running = running
            self.ended = ended
            self.runningByPurpose = runningByPurpose
        }

        public init(counting terminals: [TerminalInfo]) {
            let running = terminals.filter { $0.state == .running }
            self.init(running: running.count, ended: terminals.count - running.count,
                      runningByPurpose: Dictionary(grouping: running, by: \.purpose.rawValue).mapValues(\.count))
        }
    }

    public struct Limits: Codable, Sendable, Equatable {
        public var server: ServerUsage
        public var activePerCreator: Int
        public var agentPerCreator: Int
        public var createsPerMinute: Int
        public var serverCreatesPerMinute: Int
        public var observersPerTerminal: Int

        public init(server: ServerUsage, activePerCreator: Int, agentPerCreator: Int, createsPerMinute: Int,
                    serverCreatesPerMinute: Int, observersPerTerminal: Int) {
            self.server = server
            self.activePerCreator = activePerCreator
            self.agentPerCreator = agentPerCreator
            self.createsPerMinute = createsPerMinute
            self.serverCreatesPerMinute = serverCreatesPerMinute
            self.observersPerTerminal = observersPerTerminal
        }
    }

    public struct Device: Codable, Sendable, Equatable {
        public var name: String
        public var pinPrefix: String
        public var permissions: [String]
        public var pairedAt: Date
        public var lastConnectedAt: Date?
        /// The device's open data connections (`/v1/connect`), oldest first; nil from older servers.
        public var dataConnections: [DataConnection]?

        public init(name: String, pinPrefix: String, permissions: [String], pairedAt: Date, lastConnectedAt: Date? = nil,
                    dataConnections: [DataConnection]? = nil) {
            self.name = name
            self.pinPrefix = pinPrefix
            self.permissions = permissions
            self.pairedAt = pairedAt
            self.lastConnectedAt = lastConnectedAt
            self.dataConnections = dataConnections
        }
    }

    /// One data connection and its subscriptions: services, topics and states only, never a
    /// subscription's parameters (paths, predicates).
    public struct DataConnection: Codable, Sendable, Equatable {
        public var connectedAt: Date
        /// By channel.
        public var subscriptions: [DataSubscription]

        public init(connectedAt: Date, subscriptions: [DataSubscription]) {
            self.connectedAt = connectedAt
            self.subscriptions = subscriptions
        }
    }

    public struct DataSubscription: Codable, Sendable, Equatable {
        public var channel: UInt32
        /// A `DataServiceName`.
        public var service: String
        public var version: Int
        /// The topic's name (`status`, `list`); its parameters are never reported.
        public var topic: String
        /// Paused while the client isn't showing it; live otherwise.
        public var paused: Bool

        public init(channel: UInt32, service: String, version: Int, topic: String, paused: Bool) {
            self.channel = channel
            self.service = service
            self.version = version
            self.topic = topic
            self.paused = paused
        }

        /// `git/1`.
        public var capability: String { "\(service)/\(version)" }
    }

    /// Data connections and subscriptions over every device; nil when no device reports them
    /// (an older server, or the device API off).
    public var dataCounts: (connections: Int, live: Int, paused: Int)? {
        let reported = (devices ?? []).compactMap(\.dataConnections)
        guard !reported.isEmpty else { return nil }
        let connections = reported.flatMap { $0 }
        let subscriptions = connections.flatMap(\.subscriptions)
        let paused = subscriptions.count(where: \.paused)
        return (connections.count, subscriptions.count - paused, paused)
    }

    public struct Pairing: Codable, Sendable, Equatable {
        public var open: Bool
        public var expiresAt: Date?
        /// Devices pairing now: 1 while a PIN pairing is under way, else 0.
        public var waiting: Int

        public init(open: Bool, expiresAt: Date? = nil, waiting: Int = 0) {
            self.open = open
            self.expiresAt = expiresAt
            self.waiting = waiting
        }
    }

    public struct Account: Codable, Sendable, Equatable {
        public var enabled: Bool
        public var issuer: String?
        public var ownerBound: Bool

        public init(enabled: Bool, issuer: String? = nil, ownerBound: Bool = false) {
            self.enabled = enabled
            self.issuer = issuer
            self.ownerBound = ownerBound
        }
    }

    public var version: String
    /// A `BelfryVariant` raw value.
    public var variant: String
    public var name: String
    public var pid: Int32
    public var startedAt: Date
    public var uptimeSeconds: Int
    public var ports: Ports
    /// Nil when the paired-device API is off.
    public var key: Key?
    public var terminals: Terminals
    public var limits: Limits
    /// Nil when the paired-device API is off.
    public var devices: [Device]?
    public var pairing: Pairing?
    public var account: Account
    /// How many exec hand-offs (issue 0025) this pid has been through; nil from older servers.
    /// `startedAt` is the current image's start.
    public var handoffs: Int?
    /// The browser UI's origin (`https://<tailnet name>:<tailnet port>`, or the loopback URL with
    /// `--local-only`); nil from older servers.
    public var origin: String?
    /// What the host runs on; nil from older servers.
    public var platform: ServerPlatform?
    /// `ServerInfo.instanceID` (issue 0097); nil from older servers.
    public var instanceID: String?
    /// `ServerInfo.instance`: the server's `BelfryInstance` tag (issue 0096); nil from older servers.
    public var instance: String?
    /// How many times a server of this lineage took its terminals back from a hand-off keeper after
    /// a failed image (issue 0237), carried across hand-offs and take-backs (issue 0238); nil from
    /// older servers.
    public var takeBacks: Int?
    /// What this image's start adopted: a hand-off's or a take-back's terminals; nil for a plain
    /// start and from older servers (issue 0238).
    public var lastHandoff: HandoffOutcome?

    public init(version: String = BelfryVersion.string, variant: String, name: String, pid: Int32, startedAt: Date,
                uptimeSeconds: Int, ports: Ports, key: Key?, terminals: Terminals, limits: Limits, devices: [Device]?,
                pairing: Pairing?, account: Account, handoffs: Int? = nil, origin: String? = nil,
                platform: ServerPlatform? = nil, instanceID: String? = nil, instance: String? = nil,
                takeBacks: Int? = nil, lastHandoff: HandoffOutcome? = nil) {
        self.takeBacks = takeBacks
        self.lastHandoff = lastHandoff
        self.instanceID = instanceID
        self.instance = instance
        self.version = version
        self.variant = variant
        self.name = name
        self.pid = pid
        self.startedAt = startedAt
        self.uptimeSeconds = uptimeSeconds
        self.ports = ports
        self.key = key
        self.terminals = terminals
        self.limits = limits
        self.devices = devices
        self.pairing = pairing
        self.account = account
        self.handoffs = handoffs
        self.origin = origin
        self.platform = platform
    }
}

/// How an image came to serve the terminals it adopted (issue 0238): `BelfryStatusReport.lastHandoff`
/// and a test server's ready line.
public struct HandoffOutcome: Codable, Sendable, Equatable {
    /// The previous image of the same process exec'd this one.
    public static let handedOff = "handedOff"
    /// A new process took the terminals from the keeper of an image that died before it served.
    public static let takenBack = "takenBack"

    /// `handedOff` or `takenBack`; a newer server may send others.
    public var outcome: String
    public var at: Date
    /// Running terminals now served.
    public var running: Int
    /// Ended terminals' records adopted.
    public var ended: Int
    /// Terminals that couldn't be adopted.
    public var failed: Int

    public init(outcome: String, at: Date, running: Int, ended: Int, failed: Int) {
        self.outcome = outcome
        self.at = at
        self.running = running
        self.ended = ended
        self.failed = failed
    }
}
