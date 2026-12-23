// PairedDevices.swift

import BelfryProtocol
import Foundation
#if canImport(os)
import os
#endif

public struct DevicePermissions: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Create terminals, and control and end the ones this device created.
    public static let controlOwn = DevicePermissions(rawValue: 1 << 0)
    /// Observe terminals other devices created.
    public static let observeOthers = DevicePermissions(rawValue: 1 << 1)
    /// Observe terminals the server's own user opened locally (opt-in on the server).
    public static let observeLocal = DevicePermissions(rawValue: 1 << 2)
    /// Use the server's MCP endpoint.
    public static let mcp = DevicePermissions(rawValue: 1 << 3)
    /// Read the server's logs (`logs/1`), with controlOwn. On by default wherever controlOwn is.
    public static let logs = DevicePermissions(rawValue: 1 << 4)
    /// With controlOwn: see, control, end and forget terminals other devices or local clients
    /// created, as if its own; `creatorOnly` processes stay their creator's. Off by default, and
    /// never granted by `applyDefaultPermissions()`: only the server's user turns it on.
    public static let controlOthers = DevicePermissions(rawValue: 1 << 5)

    public static let standard: DevicePermissions = [.controlOwn, .observeOthers, .logs]

    /// Bits on by default wherever controlOwn is. A device paired before a bit existed is given
    /// it once by `PairedDeviceStore.applyDefaultPermissions()`; add a bit here when adding one
    /// like it (`exec`).
    public static let defaultOn: DevicePermissions = [.logs]

    /// Wire names, in bit order. Names a version doesn't know are ignored, so a newer server's
    /// permissions don't make an older client fail.
    public static let named: [(name: String, permission: DevicePermissions)] = [
        ("controlOwn", .controlOwn), ("observeOthers", .observeOthers), ("observeLocal", .observeLocal), ("mcp", .mcp),
        ("logs", .logs), ("controlOthers", .controlOthers),
    ]

    public var names: [String] {
        Self.named.filter { contains($0.permission) }.map(\.name)
    }

    public init(names: [String]) {
        self = Self.named.filter { names.contains($0.name) }.reduce(into: []) { $0.formUnion($1.permission) }
    }
}

public struct PairedDevice: Codable, Sendable, Hashable, Identifiable {
    public var id: KeyPin { pin }
    public var pin: KeyPin
    public var name: String
    public var pairedAt: Date
    public var lastConnectedAt: Date?
    public var permissions: DevicePermissions
    /// The `DevicePermissions.defaultOn` bits this device has already been through, granted or
    /// not, so `applyDefaultPermissions()` never grants one twice or undoes the owner's removal.
    /// Absent (empty) in files written before 0053; a device paired since starts with them all.
    public var defaultsApplied: DevicePermissions

    public init(pin: KeyPin, name: String, pairedAt: Date, lastConnectedAt: Date? = nil,
                permissions: DevicePermissions = .standard, defaultsApplied: DevicePermissions = .defaultOn) {
        self.pin = pin
        self.name = name
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.permissions = permissions
        self.defaultsApplied = defaultsApplied
    }

    private enum CodingKeys: String, CodingKey {
        case pin, name, pairedAt, lastConnectedAt, permissions, defaultsApplied
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pin = try container.decode(KeyPin.self, forKey: .pin)
        name = try container.decode(String.self, forKey: .name)
        pairedAt = try container.decode(Date.self, forKey: .pairedAt)
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        permissions = try container.decode(DevicePermissions.self, forKey: .permissions)
        defaultsApplied = try container.decodeIfPresent(DevicePermissions.self, forKey: .defaultsApplied) ?? []
    }
}

extension PairedDeviceStore {
    /// Gives each device the `DevicePermissions.defaultOn` bits it hasn't been through yet: on
    /// when it has controlOwn, and recorded in `defaultsApplied` either way, so a bit is offered
    /// once and an owner who turns it off later keeps it off. Run when the server starts.
    /// Returns the devices that were granted a bit. Throws the store's error; devices saved
    /// before it keep their change.
    @discardableResult
    public func applyDefaultPermissions() throws -> [PairedDevice] {
        var granted: [PairedDevice] = []
        for var device in all().sorted(by: { $0.pairedAt < $1.pairedAt }) {
            let pending = DevicePermissions.defaultOn.subtracting(device.defaultsApplied)
            guard !pending.isEmpty else { continue }
            let grants = device.permissions.contains(.controlOwn)
            if grants { device.permissions.formUnion(pending) }
            device.defaultsApplied.formUnion(pending)
            try save(device)
            if grants { granted.append(device) }
        }
        return granted
    }
}

/// Where paired devices are kept. The TLS verify callback is synchronous, so lookups are too.
/// `save` and `remove` throw when the change can't be persisted, and then leave the store as it
/// was.
public protocol PairedDeviceStore: Sendable {
    func device(for pin: KeyPin) -> PairedDevice?
    func all() -> [PairedDevice]
    func save(_ device: PairedDevice) throws
    func remove(_ pin: KeyPin) throws
}

public final class InMemoryPairedDeviceStore: PairedDeviceStore, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [KeyPin: PairedDevice]

    public init(_ devices: [PairedDevice] = []) {
        self.devices = Dictionary(devices.map { ($0.pin, $0) }, uniquingKeysWith: { _, new in new })
    }

    public func device(for pin: KeyPin) -> PairedDevice? { lock.withLock { devices[pin] } }
    public func all() -> [PairedDevice] { lock.withLock { Array(devices.values) } }
    public func save(_ device: PairedDevice) { lock.withLock { devices[device.pin] = device } }
    public func remove(_ pin: KeyPin) { lock.withLock { _ = devices.removeValue(forKey: pin) } }
}

/// Paired devices in a JSON file only the user can read (0600 in a 0700 folder), loaded once
/// and rewritten on every change. Holds public-key hashes and names, no secrets. A server keeps
/// the devices allowed to use it in one store; a client keeps the servers it paired with in
/// another, so pairing with a server never lets that server in.
public final class FilePairedDeviceStore: PairedDeviceStore, @unchecked Sendable {
    public enum Error: Swift.Error, Equatable {
        case unreadable(String)
        case unwritable(String)
    }

    public let url: URL
    private let lock = NSLock()
    private var devices: [KeyPin: PairedDevice]

    /// Loads `url`, or starts empty when it doesn't exist (ENOENT). Throws for any file it can't
    /// read or decode, rather than starting empty and forgetting every pairing on the next save.
    public init(url: URL) throws(Error) {
        self.url = url
        let contents: Data?
        do {
            contents = try PrivateFile.read(url)
        } catch {
            throw .unreadable("\(error)")
        }
        guard let data = contents else {
            devices = [:]
            return
        }
        do {
            let list = try JSONDecoder.pairedDevices.decodeUntrusted([PairedDevice].self, from: data)
            devices = Dictionary(list.map { ($0.pin, $0) }, uniquingKeysWith: { _, new in new })
        } catch {
            throw .unreadable("\(error)")
        }
    }

    public func device(for pin: KeyPin) -> PairedDevice? { lock.withLock { devices[pin] } }
    public func all() -> [PairedDevice] { lock.withLock { Array(devices.values) } }

    public func save(_ device: PairedDevice) throws(Error) {
        lock.lock()
        defer { lock.unlock() }
        var changed = devices
        changed[device.pin] = device
        try write(changed)
        devices = changed
    }

    public func remove(_ pin: KeyPin) throws(Error) {
        lock.lock()
        defer { lock.unlock() }
        var changed = devices
        guard changed.removeValue(forKey: pin) != nil else { return }
        try write(changed)
        devices = changed
    }

    private static var logger: Logger { BelfryLogging.logger("PairedDevices") }

    private func write(_ devices: [KeyPin: PairedDevice]) throws(Error) {
        let list = devices.values.sorted { $0.pairedAt < $1.pairedAt }
        do {
            try PrivateFile.write(try JSONEncoder.pairedDevices.encode(list), to: url)
        } catch {
            Self.logger.error("Couldn't save paired devices: \(String(describing: error), privacy: .public)")
            throw .unwritable("\(error)")
        }
    }
}

/// Files only the user can read: 0600 in a 0700 folder, replaced atomically.
package enum PrivateFile {
    /// The file's bytes, or nil only when there is no file (ENOENT). Any other failure (no
    /// permission, a folder in its place) throws, so an existing file is never taken for a
    /// missing one.
    package static func read(_ url: URL) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        if descriptor < 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    package static func write(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = folder.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

extension JSONEncoder {
    fileprivate static var pairedDevices: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }
}

extension JSONDecoder {
    fileprivate static var pairedDevices: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
