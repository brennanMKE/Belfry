// VolumesService.swift

import Foundation

/// `volumes/1`: the server's mounted volumes and their space (issue 0172).
///
/// Open `{service: "volumes", version: 1, topic: "volumes", params: VolumesParams}`; every
/// snapshot is a `VolumesSnapshot`, sent at the subscription's interval and about a second after
/// a mount or unmount. Offered to the same devices as `host/1`. Read-only; what counts as nearly
/// full is the client's to decide.
public enum VolumesService {
    public static let version = 1
    public static let topic = "volumes"
    /// Seconds between snapshots when `VolumesParams.interval` is absent.
    public static let defaultIntervalSeconds: Double = 10
    public static let intervalRange: ClosedRange<Double> = 5...60

    /// The optional fields a server fills, sent in `DataOpened.groups`. A group missing there is
    /// absent from every volume; one listed there can still be absent from some.
    public enum Group {
        /// `importantAvailableBytes`.
        public static let important = "volumes.important"
        /// `purgeableBytes`.
        public static let purgeable = "volumes.purgeable"
        /// `containerID`.
        public static let container = "volumes.container"
    }
}

/// The params of a `volumes/1` `volumes` subscription.
public struct VolumesParams: Codable, Sendable, Equatable {
    /// Seconds between snapshots, 5 to 60; `VolumesService.defaultIntervalSeconds` when absent.
    public var interval: Double?

    public init(interval: Double? = nil) {
        self.interval = interval
    }
}

public struct VolumesSnapshot: Codable, Sendable, Equatable {
    /// The volumes a person would recognize: the root first, then by mount path. File systems the
    /// platform hides are left out.
    public var volumes: [Volume]
    public var sampledAt: Date

    public init(volumes: [Volume], sampledAt: Date) {
        self.volumes = volumes
        self.sampledAt = sampledAt
    }
}

public struct Volume: Codable, Sendable, Equatable, Identifiable {
    /// Opaque, unique in a snapshot and the same from one snapshot to the next.
    public var id: String
    public var name: String
    public var mountPath: String
    /// The kernel's name for it: `apfs`, `hfs`, `exfat`, `msdos`, `smbfs`, `nfs`, `ext4`.
    public var fileSystem: String
    public var kind: VolumeKind
    /// A `VolumeBus`, or a value a newer server added; absent when unknown.
    public var bus: String?
    public var isRoot: Bool
    public var isEjectable: Bool
    public var isRemovable: Bool
    public var isReadOnly: Bool
    /// On APFS, the container's. 0, with `availableBytes` 0, when it was never measured.
    public var totalBytes: DataBytes
    /// What a user other than root can still write. Volumes that share a container share it.
    public var availableBytes: DataBytes
    /// macOS, internal volumes: the space it can make for something the user asked for, by
    /// purging. Absent when the system gives no value.
    public var importantAvailableBytes: DataBytes?
    /// `importantAvailableBytes` less `availableBytes`, never below 0; absent when that one is.
    public var purgeableBytes: DataBytes?
    /// Opaque: volumes with the same value share their space, so a client counts it once.
    public var containerID: String?
    /// Network volumes: the server's host name or address alone, never a user, port or share.
    public var server: String?
    public var state: VolumeState

    public init(id: String, name: String, mountPath: String, fileSystem: String, kind: VolumeKind, bus: String? = nil,
                isRoot: Bool = false, isEjectable: Bool = false, isRemovable: Bool = false, isReadOnly: Bool = false,
                totalBytes: DataBytes, availableBytes: DataBytes, importantAvailableBytes: DataBytes? = nil,
                purgeableBytes: DataBytes? = nil, containerID: String? = nil, server: String? = nil,
                state: VolumeState = .ok) {
        self.id = id
        self.name = name
        self.mountPath = mountPath
        self.fileSystem = fileSystem
        self.kind = kind
        self.bus = bus
        self.isRoot = isRoot
        self.isEjectable = isEjectable
        self.isRemovable = isRemovable
        self.isReadOnly = isReadOnly
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.importantAvailableBytes = importantAvailableBytes
        self.purgeableBytes = purgeableBytes
        self.containerID = containerID
        self.server = server
        self.state = state
    }
}

/// A client treats an unknown kind as `external`.
public enum VolumeKind: BelfryOpenEnum {
    case `internal`
    case external
    case diskImage
    case network
    case unknown(String)

    public static let allCases: [VolumeKind] = [.internal, .external, .diskImage, .network]

    public var rawValue: String {
        switch self {
        case .internal: "internal"
        case .external: "external"
        case .diskImage: "diskImage"
        case .network: "network"
        case .unknown(let value): value
        }
    }
}

/// A client treats an unknown state as `notResponding`.
public enum VolumeState: BelfryOpenEnum {
    case ok
    /// It didn't answer in time: the sizes are the last ones known.
    case notResponding
    case unknown(String)

    public static let allCases: [VolumeState] = [.ok, .notResponding]

    public var rawValue: String {
        switch self {
        case .ok: "ok"
        case .notResponding: "notResponding"
        case .unknown(let value): value
        }
    }
}

/// The values of `Volume.bus` so far.
public enum VolumeBus {
    public static let usb = "usb"
    public static let thunderbolt = "thunderbolt"
    public static let pci = "pci"
    public static let appleFabric = "appleFabric"
    public static let sata = "sata"
    public static let sdCard = "sdCard"
    public static let virtual = "virtual"
}
