// KnownAccess.swift

import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#endif

/// The guarded places (`ProtectedLocations`) this process has already read in, so looking there
/// again can't raise a privacy prompt (issue 0273). Holds no more than which volumes and which of
/// Desktop, Documents and Downloads; never logged. Off macOS nothing is guarded.
public final class KnownAccess: Sendable {
    /// One place macOS asks about as a whole.
    public enum Place: Codable, Hashable, Sendable {
        /// `Desktop`, `Documents` or `Downloads`, folded.
        case homeFolder(String)
        /// A mounted volume. Another mount at the same path, or the same one after a remount as
        /// another device, is another place.
        case volume(path: String, source: String, id: UInt64)
    }

    /// One line of the mount table.
    public struct Mount: Sendable, Equatable {
        public var path: String
        public var source: String
        public var id: UInt64
        public var isSystem: Bool

        public init(path: String, source: String, id: UInt64, isSystem: Bool) {
            self.path = path
            self.source = source
            self.id = id
            self.isSystem = isSystem
        }
    }

    private let mounts: @Sendable () -> [Mount]
    private let fullDiskAccess: @Sendable () -> Bool
    private let places: Mutex<Set<Place>>

    /// `fullDiskAccess` must never raise a prompt.
    public init(mounts: @escaping @Sendable () -> [Mount] = KnownAccess.systemMounts,
                fullDiskAccess: @escaping @Sendable () -> Bool = { false }) {
        self.mounts = mounts
        self.fullDiskAccess = fullDiskAccess
        places = Mutex([])
    }

    /// For a hand-off: the next image of the same signed program has the same access.
    public func export() -> [Place] { Array(places.withLock { $0 }) }
    public func restore(_ known: [Place]) { places.withLock { $0.formUnion(known) } }

    /// Something in the folder at `path`, with its symlinks resolved, was read.
    public func didRead(_ path: String, homes: [String]) {
        guard let place = place(of: path, homes: homes, in: mounts()) else { return }
        _ = places.withLock { $0.insert(place) }
    }

    /// macOS refused something at `path`.
    public func wasRefused(_ path: String, homes: [String]) {
        guard let place = place(of: path, homes: homes, in: mounts()) else { return }
        _ = places.withLock { $0.remove(place) }
    }

    /// A check for one lookup, which reads the mount table once at most. It asks the system for
    /// nothing at the path itself.
    func check(homes: [String]) -> (String) -> Bool {
        var table: [Mount]?
        var full: Bool?
        return { path in
            if table == nil { table = self.mounts() }
            guard let place = self.place(of: path, homes: homes, in: table ?? []) else { return false }
            if self.places.withLock({ $0.contains(place) }) { return true }
            if full == nil { full = self.fullDiskAccess() }
            return full ?? false
        }
    }

    /// Nil when `path` is in no guarded place, or in one that isn't asked about as a whole: iCloud
    /// Drive and the cloud providers' folders, and a name under `/Volumes` that nothing is mounted at.
    private func place(of path: String, homes: [String], in mounts: [Mount]) -> Place? {
        let parts = ProtectedLocations.foldedComponents(path)
        let homes = homes.map(ProtectedLocations.foldedComponents)
        for spelling in [parts, parts.starts(with: ProtectedLocations.dataVolume) ? Array(parts.dropFirst(ProtectedLocations.dataVolume.count)) : []] {
            for home in homes where spelling.starts(with: home) && spelling.count > home.count {
                let rest = Array(spelling.dropFirst(home.count))
                if Self.homeFolders.contains(rest[0]) { return .homeFolder(rest[0]) }
                if ProtectedLocations.inHomeFolder(spelling, homes: [home]) { return nil }
            }
        }
        let mount = mounts.map { (mount: $0, parts: ProtectedLocations.foldedComponents($0.path)) }
            .filter { parts.starts(with: $0.parts) }.max { $0.parts.count < $1.parts.count }?.mount
        guard let mount, !mount.isSystem else { return nil }
        return .volume(path: mount.path, source: mount.source, id: mount.id)
    }

    private static let homeFolders = Set(["Desktop", "Documents", "Downloads"].map(ProtectedLocations.folded))

    /// The kernel's mount table, which never waits for a volume.
    public static func systemMounts() -> [Mount] {
        #if os(macOS)
        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard count > 0, let table else { return [] }
        defer { free(table) }
        return (0..<Int(count)).map { index in
            let entry = table[index]
            func text<Field>(_ field: Field) -> String {
                withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            }
            let id = UInt64(UInt32(bitPattern: entry.f_fsid.val.0)) << 32 | UInt64(UInt32(bitPattern: entry.f_fsid.val.1))
            return Mount(path: text(entry.f_mntonname), source: text(entry.f_mntfromname), id: id,
                         isSystem: ProtectedLocations.isSystemMount(entry))
        }
        #else
        []
        #endif
    }

    /// Whether this process has Full Disk Access, which covers every place: the user's own privacy
    /// database opens for reading only then. macOS refuses it without a prompt, checked on macOS 26
    /// alone, so a later one is never asked and answers false.
    public static func hasFullDiskAccess(home: String, major: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> Bool {
        #if os(macOS)
        guard major <= newestCheckedSystem else { return false }
        let descriptor = open(home + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
        #else
        false
        #endif
    }

    static let newestCheckedSystem = 26
}
