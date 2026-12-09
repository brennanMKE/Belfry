// PairedDevices.swift

import BelfryProtocol
import Foundation
import os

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

    public static let standard: DevicePermissions = [.controlOwn, .observeOthers]

    /// Wire names, in bit order. Names a version doesn't know are ignored, so a newer server's
    /// permissions don't make an older client fail.
    public static let named: [(name: String, permission: DevicePermissions)] = [
        ("controlOwn", .controlOwn), ("observeOthers", .observeOthers), ("observeLocal", .observeLocal), ("mcp", .mcp),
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

    public init(pin: KeyPin, name: String, pairedAt: Date, lastConnectedAt: Date? = nil,
                permissions: DevicePermissions = .standard) {
        self.pin = pin
        self.name = name
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
        self.permissions = permissions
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
            let list = try JSONDecoder.pairedDevices.decode([PairedDevice].self, from: data)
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
enum PrivateFile {
    /// The file's bytes, or nil only when there is no file (ENOENT). Any other failure (no
    /// permission, a folder in its place) throws, so an existing file is never taken for a
    /// missing one.
    static func read(_ url: URL) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        if descriptor < 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    static func write(_ data: Data, to url: URL) throws {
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
