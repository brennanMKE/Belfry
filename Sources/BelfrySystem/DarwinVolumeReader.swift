// DarwinVolumeReader.swift

#if canImport(Darwin)
import BelfryProtocol
import Darwin
import DiskArbitration
import Foundation
import Synchronization

/// The macOS `VolumeReader`: `getmntinfo_r_np(MNT_NOWAIT)` for the mounts, DiskArbitration for
/// what they are on, `statfs` for fresh sizes, and the important-use capacity of internal volumes
/// only, since on a removable or network volume that call might raise a privacy prompt.
public struct DarwinVolumeReader: VolumeReader {
    public init() {}

    public var groups: [String] {
        [VolumesService.Group.important, VolumesService.Group.purgeable, VolumesService.Group.container]
    }

    /// One entry of the mount table.
    struct Mount: Equatable {
        var source: String
        var path: String
        var fileSystem: String
        var flags: UInt32
        var space: VolumeSpace

        /// What Finder shows: not marked "don't browse", and not a kernel file system.
        var isShown: Bool {
            flags & UInt32(MNT_DONTBROWSE) == 0 && !["devfs", "autofs"].contains(fileSystem)
        }
    }

    /// What DiskArbitration says about a mount's disk.
    struct Disk: Equatable {
        var volumeUUID: String?
        var volumeName: String?
        var isInternal: Bool?
        var isEjectable = false
        var isRemovable = false
        /// `USB`, `Apple Fabric`, `Virtual Interface`.
        var deviceProtocol: String?
        var deviceModel: String?
        /// The whole disk's media UUID; for APFS, the container's.
        var wholeUUID: String?
    }

    public func volumes() throws -> [Volume] {
        let mounts = try Self.mounts().filter(\.isShown)
        let session = DASessionCreate(nil)
        return VolumeNaming.ordered(mounts.map { mount in
            Self.volume(mount, disk: session.flatMap { Self.disk(mount, session: $0) })
        })
    }

    public func space(of volume: Volume) -> VolumeSpace? {
        var info = statfs()
        guard statfs(volume.mountPath, &info) == 0 else { return nil }
        var space = Self.space(info)
        if volume.kind == .internal {
            let url = URL(fileURLWithPath: volume.mountPath, isDirectory: true)
            let important = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
            space.importantAvailableBytes = important.flatMap { $0 >= 0 ? DataBytes($0) : nil }
        }
        return space
    }

    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard let watcher = MountWatcher(onChange: { continuation.yield() }) else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { _ in watcher.stop() }
        return stream
    }

    static func mounts() throws -> [Mount] {
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard count > 0, let table else { throw VolumeReaderError(call: "getmntinfo", code: errno) }
        defer { free(table) }
        return (0..<Int(count)).map { index in
            let entry = table[index]
            return Mount(source: string(entry.f_mntfromname), path: string(entry.f_mntonname),
                         fileSystem: string(entry.f_fstypename), flags: entry.f_flags, space: space(entry))
        }
    }

    static func volume(_ mount: Mount, disk: Disk?) -> Volume {
        let isRoot = mount.path == "/"
        let isNetwork = mount.flags & UInt32(MNT_LOCAL) == 0
        let isDiskImage = disk?.deviceModel == "Disk Image"
        let kind: VolumeKind
        if isNetwork {
            kind = .network
        } else if isDiskImage {
            kind = .diskImage
        } else if isRoot {
            // A virtual machine's disk doesn't say; only a startup disk that says otherwise is external.
            kind = disk?.isInternal == false ? .external : .internal
        } else {
            // A card in a built-in slot is on an internal device, but isn't an internal disk.
            kind = disk?.isInternal == true && disk?.isRemovable != true ? .internal : .external
        }
        let server = isNetwork ? VolumeNaming.server(of: mount.source) : nil
        let name = disk?.volumeName.flatMap { $0.isEmpty ? nil : $0 } ?? VolumeNaming.lastComponent(mount.path)
        return Volume(
            id: disk?.volumeUUID ?? VolumeNaming.hashedID(isNetwork ? server ?? "" : mount.source, mount.path),
            name: name, mountPath: mount.path, fileSystem: mount.fileSystem, kind: kind,
            bus: isNetwork ? nil : bus(disk?.deviceProtocol), isRoot: isRoot, isEjectable: disk?.isEjectable ?? false,
            isRemovable: disk?.isRemovable ?? false, isReadOnly: isReadOnly(mount),
            totalBytes: mount.space.totalBytes, availableBytes: min(mount.space.availableBytes, mount.space.totalBytes),
            containerID: mount.fileSystem == "apfs" ? disk?.wholeUUID : nil, server: server)
    }

    /// The startup volume is a sealed read-only snapshot, but what it stands for is writable.
    private static func isReadOnly(_ mount: Mount) -> Bool {
        mount.flags & UInt32(MNT_RDONLY) != 0 && !(mount.path == "/" && mount.flags & UInt32(MNT_SNAPSHOT) != 0)
    }

    static func bus(_ deviceProtocol: String?) -> String? {
        switch deviceProtocol {
        case "USB": VolumeBus.usb
        case "Thunderbolt": VolumeBus.thunderbolt
        case "PCI", "PCI-Express": VolumeBus.pci
        case "Apple Fabric": VolumeBus.appleFabric
        case "SATA", "ATA": VolumeBus.sata
        case "Secure Digital": VolumeBus.sdCard
        case "Virtual Interface": VolumeBus.virtual
        default: nil
        }
    }

    private static func disk(_ mount: Mount, session: DASession) -> Disk? {
        guard mount.source.hasPrefix("/dev/"), let disk = DADiskCreateFromBSDName(nil, session, mount.source),
              let values = DADiskCopyDescription(disk) as? [CFString: Any] else { return nil }
        func uuid(_ value: Any?) -> String? {
            guard let value, CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() else { return nil }
            return CFUUIDCreateString(nil, (value as! CFUUID)) as String?
        }
        let whole = DADiskCopyWholeDisk(disk).flatMap { DADiskCopyDescription($0) as? [CFString: Any] }
        return Disk(volumeUUID: uuid(values[kDADiskDescriptionVolumeUUIDKey]),
                    volumeName: values[kDADiskDescriptionVolumeNameKey] as? String,
                    isInternal: values[kDADiskDescriptionDeviceInternalKey] as? Bool,
                    isEjectable: values[kDADiskDescriptionMediaEjectableKey] as? Bool ?? false,
                    isRemovable: values[kDADiskDescriptionMediaRemovableKey] as? Bool ?? false,
                    deviceProtocol: values[kDADiskDescriptionDeviceProtocolKey] as? String,
                    deviceModel: (values[kDADiskDescriptionDeviceModelKey] as? String)?.trimmingCharacters(in: .whitespaces),
                    wholeUUID: uuid(whole?[kDADiskDescriptionMediaUUIDKey]))
    }

    private static func space(_ info: statfs) -> VolumeSpace {
        let block = DataBytes(info.f_bsize)
        return VolumeSpace(totalBytes: info.f_blocks.multipliedReportingOverflow(by: block).partialValue,
                           availableBytes: info.f_bavail.multipliedReportingOverflow(by: block).partialValue)
    }

    private static func string<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// Calls `onChange` when the shown mounts change. DiskArbitration also reports every disk at the
/// start and changes that mount nothing, so each callback is checked against the mount table.
private final class MountWatcher: Sendable {
    private let queue = DispatchQueue(label: "belfry.mount-watcher")
    private let onChange: @Sendable () -> Void
    private let mounted: Mutex<Set<String>>
    /// Only used by `init` and `stop`.
    nonisolated(unsafe) private let session: DASession

    init?(onChange: @escaping @Sendable () -> Void) {
        guard let session = DASessionCreate(nil) else { return nil }
        self.session = session
        self.onChange = onChange
        mounted = Mutex(Self.shown() ?? [])
        // Held by the registrations until `stop` has drained the queue.
        let context = Unmanaged.passRetained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, context in MountWatcher.changed(context) }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, context in MountWatcher.changed(context) }, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, [kDADiskDescriptionVolumePathKey] as CFArray,
                                                 { _, _, context in MountWatcher.changed(context) }, context)
        DASessionSetDispatchQueue(session, queue)
    }

    /// Called once.
    func stop() {
        DASessionSetDispatchQueue(session, nil)
        queue.async { Unmanaged.passUnretained(self).release() }
    }

    private static func changed(_ context: UnsafeMutableRawPointer?) {
        guard let context else { return }
        let watcher = Unmanaged<MountWatcher>.fromOpaque(context).takeUnretainedValue()
        guard let now = shown() else { return }
        let isNew = watcher.mounted.withLock { mounted in
            defer { mounted = now }
            return mounted != now
        }
        if isNew { watcher.onChange() }
    }

    private static func shown() -> Set<String>? {
        (try? DarwinVolumeReader.mounts()).map { Set($0.filter(\.isShown).map { "\($0.source)\n\($0.path)" }) }
    }
}
#endif
