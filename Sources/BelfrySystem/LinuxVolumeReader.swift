// LinuxVolumeReader.swift

import BelfryProtocol
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// `/proc/self/mountinfo`, parsed on every platform so its tests run on macOS too.
struct LinuxMount: Equatable {
    var path: String
    /// The part of the file system mounted here; not `/` for a bind mount or a btrfs subvolume.
    var root: String
    var fileSystem: String
    var source: String
    var isReadOnly: Bool

    static let networkFileSystems: Set<String> = ["nfs", "nfs4", "cifs", "smb3", "smbfs", "9p", "ceph", "afs", "fuse.sshfs", "davfs",
                                                  "fuse.davfs2", "fuse.rclone", "fuse.glusterfs"]
    /// On a device, but packages (snaps) rather than storage.
    static let hiddenFileSystems: Set<String> = ["squashfs", "erofs", "devtmpfs", "tmpfs", "ramfs"]

    var isNetwork: Bool { Self.networkFileSystems.contains(fileSystem) }

    /// Kernel file systems have no device, so what has one, is on the network or is the root shows.
    var isShown: Bool {
        if path == "/" || isNetwork { return true }
        return (source.hasPrefix("/dev/") || fileSystem == "zfs") && !Self.hiddenFileSystems.contains(fileSystem)
    }

    /// `36 35 98:0 /root /mount rw,noatime master:1 - ext4 /dev/root rw`
    init?(line: Substring) {
        let fields = line.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count >= 10, let dash = fields[6...].firstIndex(of: "-"), fields.count > dash + 2 else { return nil }
        root = Self.unescaped(fields[3])
        path = Self.unescaped(fields[4])
        fileSystem = String(fields[dash + 1])
        source = Self.unescaped(fields[dash + 2])
        let superOptions = fields.count > dash + 3 ? fields[dash + 3] : ""
        isReadOnly = (fields[5].split(separator: ",") + superOptions.split(separator: ",")).contains("ro")
    }

    /// The mounts to show: the last one on each path (it covers the others), and one per device,
    /// preferring the root, then a whole file system to a bind mount, then the shortest path.
    static func shown(in mountinfo: String) -> [LinuxMount] {
        var byPath: [String: LinuxMount] = [:]
        for mount in mountinfo.split(separator: "\n").compactMap(LinuxMount.init(line:)) { byPath[mount.path] = mount }
        var seen: Set<String> = []
        func rank(_ mount: LinuxMount) -> (Int, Int, Int, String) {
            (mount.path == "/" ? 0 : 1, mount.root == "/" ? 0 : 1, mount.path.utf8.count, mount.path)
        }
        return byPath.values.filter(\.isShown).sorted { rank($0) < rank($1) }.filter { seen.insert($0.source).inserted }
    }

    /// The kernel writes space, tab, newline and backslash as `\040` and so on.
    static func unescaped(_ field: Substring) -> String {
        guard field.contains("\\") else { return String(field) }
        let bytes = Array(field.utf8)
        var plain: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "\\"), index + 3 < bytes.count,
               let value = UInt8(String(decoding: bytes[(index + 1)...(index + 3)], as: UTF8.self), radix: 8) {
                plain.append(value)
                index += 4
            } else {
                plain.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: plain, as: UTF8.self)
    }
}

/// What sysfs says about a block device.
struct LinuxDisk: Equatable {
    /// `/sys/class/block/sda1` resolved: `/sys/devices/pci0000:00/.../usb1/.../block/sda/sda1`.
    var devicePath: String
    var isRemovable = false
    var uuid: String?

    var bus: String? {
        let parts = devicePath.split(separator: "/")
        func has(_ prefix: String) -> Bool {
            parts.contains { $0.hasPrefix(prefix) && $0.dropFirst(prefix.count).first?.isNumber == true }
        }
        if has("usb") { return VolumeBus.usb }
        if has("mmc") { return VolumeBus.sdCard }
        if has("ata") { return VolumeBus.sata }
        if has("nvme") { return VolumeBus.pci }
        if has("virtio") || parts.contains("virtual") { return VolumeBus.virtual }
        return nil
    }

    var isLoop: Bool { VolumeNaming.lastComponent(devicePath).hasPrefix("loop") }
}

extension LinuxMount {
    func volume(disk: LinuxDisk?, space: VolumeSpace? = nil) -> Volume {
        let isRoot = path == "/"
        let kind: VolumeKind = if isNetwork {
            .network
        } else if isRoot {
            .internal
        } else if disk?.isLoop == true {
            .diskImage
        } else {
            disk?.isRemovable == true || disk?.bus == VolumeBus.usb ? .external : .internal
        }
        let server = isNetwork ? VolumeNaming.server(of: source) : nil
        return Volume(id: disk?.uuid ?? VolumeNaming.hashedID(isNetwork ? server ?? "" : source, path),
                      name: VolumeNaming.lastComponent(path), mountPath: path, fileSystem: fileSystem, kind: kind,
                      bus: isNetwork ? nil : disk?.bus, isRoot: isRoot, isEjectable: disk?.isRemovable ?? false,
                      isRemovable: disk?.isRemovable ?? false, isReadOnly: isReadOnly,
                      totalBytes: space?.totalBytes ?? 0, availableBytes: space?.availableBytes ?? 0, server: server)
    }
}

#if os(Linux)
/// The Linux `VolumeReader`: `/proc/self/mountinfo` for the mounts, sysfs and `/dev/disk/by-uuid`
/// for the devices, `statvfs` for sizes. The kernel keeps no sizes in the mount table, so a volume
/// that never answered has 0.
public struct LinuxVolumeReader: VolumeReader {
    static let mountinfo = "/proc/self/mountinfo"

    public init() {}

    public var groups: [String] { [] }

    public func volumes() throws -> [Volume] {
        guard let data = FileManager.default.contents(atPath: Self.mountinfo) else {
            throw VolumeReaderError(call: "mountinfo", code: errno)
        }
        let uuids = Self.uuids()
        return VolumeNaming.ordered(LinuxMount.shown(in: String(decoding: data, as: UTF8.self)).map { mount in
            mount.volume(disk: Self.disk(mount.source, uuids: uuids))
        })
    }

    public func space(of volume: Volume) -> VolumeSpace? {
        var info = statvfs()
        guard statvfs(volume.mountPath, &info) == 0 else { return nil }
        let block = DataBytes(info.f_frsize)
        return VolumeSpace(totalBytes: DataBytes(info.f_blocks) * block, availableBytes: DataBytes(info.f_bavail) * block)
    }

    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let table = open(Self.mountinfo, O_RDONLY | O_CLOEXEC)
        var ends: [Int32] = [-1, -1]
        guard table >= 0, socketpair(AF_UNIX, Self.stopSocketType, 0, &ends) == 0 else {
            if table >= 0 { close(table) }
            continuation.finish()
            return stream
        }
        let (stopped, stop) = (ends[0], ends[1])
        continuation.onTermination = { _ in close(stop) }
        Thread.detachNewThread {
            defer {
                close(table)
                close(stopped)
            }
            while true {
                // The mount table is always readable; a change shows as POLLPRI and POLLERR.
                var watched = [pollfd(fd: table, events: Int16(POLLPRI), revents: 0),
                               pollfd(fd: stopped, events: Int16(POLLIN), revents: 0)]
                let ready = poll(&watched, 2, -1)
                if ready < 0, errno == EINTR { continue }
                guard ready > 0, watched[1].revents == 0 else { break }
                continuation.yield()
            }
            continuation.finish()
        }
        return stream
    }

    /// Closed on exec from the start. Glibc's module has no `pipe2`.
    private static var stopSocketType: Int32 {
        #if canImport(Glibc)
        Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue)
        #else
        SOCK_STREAM | SOCK_CLOEXEC
        #endif
    }

    private static func uuids() -> [String: String] {
        let folder = "/dev/disk/by-uuid"
        var uuids: [String: String] = [:]
        for uuid in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
            if let device = LocalFileReader.realpath("\(folder)/\(uuid)") { uuids[device] = uuid }
        }
        return uuids
    }

    private static func disk(_ source: String, uuids: [String: String]) -> LinuxDisk? {
        guard source.hasPrefix("/dev/"), let device = LocalFileReader.realpath(source),
              let path = LocalFileReader.realpath("/sys/class/block/" + VolumeNaming.lastComponent(device)) else { return nil }
        // A partition has no `removable`; its disk, the folder above, does.
        let flag = [path, (path as NSString).deletingLastPathComponent].lazy
            .compactMap { FileManager.default.contents(atPath: $0 + "/removable") }.first
        return LinuxDisk(devicePath: path, isRemovable: flag?.first == UInt8(ascii: "1"), uuid: uuids[device])
    }
}
#endif
