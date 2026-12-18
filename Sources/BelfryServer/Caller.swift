// Caller.swift

import BelfryIdentity
import BelfryProtocol
import Foundation

/// A paired device making a request, with the permissions the server's user gave it, and the
/// rules for what it may do with each terminal:
///
/// | Terminal | List and observe | Control, end, forget |
/// |---|---|---|
/// | created by this device | always | with `controlOwn` |
/// | created by another device | with `observeOthers` | never |
/// | created on this Mac (local or unknown creator) | with `observeLocal` | never |
///
/// Creating needs `controlOwn`. A terminal the device may not see is reported as missing
/// (`notFound`), so its existence doesn't leak; one it may see but not act on is `notPermitted`.
public struct Caller: Sendable, Hashable {
    public var device: PairedDevice

    public init(device: PairedDevice) {
        self.device = device
    }

    /// What providers get; `creator` on terminals it creates is this device.
    public var identity: ClientIdentity {
        ClientIdentity(deviceName: device.name, keyHash: device.pin.hex)
    }

    public var permissions: DevicePermissions { device.permissions }

    public var info: DeviceInfo {
        DeviceInfo(deviceName: device.name, keyHash: device.pin.hex, permissions: permissions.names)
    }

    public enum Action: Sendable {
        case observe
        case control
        case terminate
        case forget
    }

    func owns(_ terminal: TerminalInfo) -> Bool {
        terminal.creator?.keyHash == device.pin.hex
    }

    public func canSee(_ terminal: TerminalInfo) -> Bool {
        canSee(creator: terminal.creator)
    }

    /// `canSee` for a terminal created by `creator`, which may no longer be listed (a record). A
    /// creator type this build doesn't know (a record a newer build wrote) is not known to be
    /// local, so it needs `observeOthers`.
    public func canSee(creator: TerminalCreator?) -> Bool {
        if creator?.keyHash == device.pin.hex { return true }
        if case .unknown = creator { return permissions.contains(.observeOthers) }
        return permissions.contains(creator?.keyHash == nil ? .observeLocal : .observeOthers)
    }

    public func checkCreate() throws(PTYProviderError) {
        guard permissions.contains(.controlOwn) else {
            throw .notPermitted("this device may not create terminals")
        }
    }

    /// Throws `notFound` for a terminal this device may not see, `notPermitted` for one it may
    /// see but not act on this way.
    public func check(_ action: Action, on terminal: TerminalInfo) throws(PTYProviderError) {
        guard canSee(terminal) else { throw .notFound(terminal.id) }
        switch action {
        case .observe:
            return
        case .control, .terminate, .forget:
            guard owns(terminal) else {
                throw .notPermitted(terminal.creator?.keyHash == nil
                    ? "terminals opened on this Mac can only be observed"
                    : "only the device that created this terminal may do that")
            }
            guard permissions.contains(.controlOwn) else {
                throw .notPermitted("this device may only observe")
            }
        }
    }
}

extension Caller {
    /// Who is calling, from the connection's client-certificate pin: the paired device with
    /// that key, or a refusal. A missing pin (a cleartext connection) is refused, never trusted.
    static func resolve(_ pin: KeyPin?, in devices: any PairedDeviceStore) throws(PTYProviderError) -> Caller {
        guard let pin else { throw .notPermitted("the server can't identify this device") }
        guard let device = devices.device(for: pin) else { throw .notPermitted("this device is not paired") }
        return Caller(device: device)
    }
}
