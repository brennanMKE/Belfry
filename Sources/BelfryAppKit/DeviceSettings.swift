// DeviceSettings.swift

#if os(macOS)
import BelfryIdentity
import BelfryProtocol
import Foundation

/// The permissions the Devices window toggles, by wire name, with what each one allows.
public enum DevicePermissionOption {
    public static let all: [(name: String, title: String)] = DevicePermissions.named.map { ($0.name, title($0.name)) }

    static func title(_ name: String) -> String {
        switch name {
        case "controlOwn": "Create and control its own terminals"
        case "observeOthers": "Watch terminals other devices created"
        case "observeLocal": "Watch terminals opened on this Mac"
        case "mcp": "Use the MCP endpoint"
        case "logs": "Read this Mac's logs"
        case "controlOthers": "Control and end terminals other devices or this Mac opened, except agents (with control of its own)"
        default: name
        }
    }

    /// `device`'s permissions with `name` turned on or off, in wire order.
    public static func toggled(_ permissions: [String], _ name: String, on: Bool) -> [String] {
        var set = DevicePermissions(names: permissions)
        guard let permission = DevicePermissions.named.first(where: { $0.name == name })?.permission else { return permissions }
        if on { set.insert(permission) } else { set.remove(permission) }
        return set.names
    }
}

/// Limits from the status report, as label/value rows for Settings.
public enum LimitRows {
    public static let activePerCreatorLabel = "Active per creator"

    /// Without `editingActivePerCreator`'s row when Settings shows it as a field (issue 0171).
    public static func rows(_ limits: BelfryStatusReport.Limits,
                            editingActivePerCreator: Bool = false) -> [(label: String, value: String)] {
        [
            ("Running terminals", "\(limits.server.active) of \(limits.server.limit)"),
            editingActivePerCreator ? nil : (activePerCreatorLabel, "\(limits.activePerCreator)"),
            ("Agent terminals per creator", "\(limits.agentPerCreator)"),
            ("Creates per minute (per creator)", "\(limits.createsPerMinute)"),
            ("Creates per minute (server)", "\(limits.serverCreatesPerMinute)"),
            ("Observers per terminal", "\(limits.observersPerTerminal)"),
        ].compactMap { $0 }
    }

    /// Said under the field.
    public static func activePerCreatorNote(_ limits: LocalTerminalLimits) -> String {
        "Running terminals per paired device, local client or browser: \(limits.activePerCreatorMin) to "
            + "\(limits.activePerCreatorMax), default \(limits.activePerCreatorDefault). Applies at once and is kept across "
            + "restarts; lowering it never ends running terminals."
    }

    /// Whether Set sends `value`: a change within the bounds.
    public static func canSet(_ value: Int, _ limits: LocalTerminalLimits) -> Bool {
        value != limits.activePerCreator && (limits.activePerCreatorMin...limits.activePerCreatorMax).contains(value)
    }
}
#endif
