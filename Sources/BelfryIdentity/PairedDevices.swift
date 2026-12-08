// PairedDevices.swift

import Foundation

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
public protocol PairedDeviceStore: Sendable {
    func device(for pin: KeyPin) -> PairedDevice?
    func all() -> [PairedDevice]
    func save(_ device: PairedDevice)
    func remove(_ pin: KeyPin)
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
