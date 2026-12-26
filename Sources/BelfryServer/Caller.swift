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
/// | created by another device | with `observeOthers`, or `controlOwn` + `controlOthers` | with `controlOwn` + `controlOthers` |
/// | created on this Mac (local creator, or none recorded) | with `observeLocal`, or `controlOwn` + `controlOthers` | with `controlOwn` + `controlOthers` |
/// | unknown creator type | with `observeOthers`, or `controlOwn` + `controlOthers` | with `controlOwn` + `controlOthers` |
///
/// A `creatorOnly` process (an agent) that isn't this device's can't be controlled or ended by
/// it even with `controlOthers`; it may forget one that has exited. Creating needs `controlOwn`.
/// A terminal the device may not see is reported as missing (`notFound`), so its existence
/// doesn't leak; one it may see but not act on is `notPermitted`.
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

    /// `controlOthers` counts only with `controlOwn`.
    public var controlsOthers: Bool {
        permissions.isSuperset(of: [.controlOwn, .controlOthers])
    }

    public func canSee(_ terminal: TerminalInfo) -> Bool {
        canSee(creator: terminal.creator)
    }

    /// `canSee` for a terminal created by `creator`, which may no longer be listed (a record). A
    /// creator type this build doesn't know (a record a newer build wrote) is not known to be
    /// local, so it needs `observeOthers` (or `controlsOthers`, which sees every creator).
    public func canSee(creator: TerminalCreator?) -> Bool {
        if creator?.keyHash == device.pin.hex || controlsOthers { return true }
        if case .unknown = creator { return permissions.contains(.observeOthers) }
        return permissions.contains(creator?.keyHash == nil ? .observeLocal : .observeOthers)
    }

    /// Whether `other`, the same device with other permissions, may see exactly what this one may.
    func seesTheSameTerminals(as other: Caller) -> Bool {
        let creators: [TerminalCreator?] = [nil, .device(name: "", keyHash: ""), .unknown(type: "")]
        return creators.allSatisfy { canSee(creator: $0) == other.canSee(creator: $0) }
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
            if owns(terminal) {
                guard permissions.contains(.controlOwn) else {
                    throw .notPermitted("this device may only observe")
                }
                return
            }
            guard controlsOthers else {
                throw .notPermitted(terminal.creator?.keyHash == nil
                    ? "terminals opened on this Mac can only be observed"
                    : "only the device that created this terminal may do that")
            }
            if action != .forget, terminal.controllerPolicy.restrictsControlToCreator {
                throw .notPermitted("only the creator of this process may control it")
            }
        }
    }

    /// Whether this device may still hold a stream in `role` on `terminal`; a permission change
    /// drops the streams it may not.
    public func mayHold(_ role: TerminalRole, on terminal: TerminalInfo) -> Bool {
        do {
            try check(role == .controller ? .control : .observe, on: terminal)
            return true
        } catch {
            return false
        }
    }
}

extension Caller {
    /// With the "not permitted: " prefix, `BelfryCloseReason.notIdentified` and `.notPaired`.
    static let unidentified = "the server can't identify this device"
    static let unpaired = "this device is not paired"

    /// Who is calling, from the connection's client-certificate pin: the paired device with
    /// that key, or a refusal. A missing pin (a cleartext connection) is refused, never trusted.
    static func resolve(_ pin: KeyPin?, in devices: any PairedDeviceStore) throws(PTYProviderError) -> Caller {
        guard let pin else { throw .notPermitted(unidentified) }
        guard let device = devices.device(for: pin) else { throw .notPermitted(unpaired) }
        return Caller(device: device)
    }
}
