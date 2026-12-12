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
    public static func rows(_ limits: BelfryStatusReport.Limits) -> [(label: String, value: String)] {
        [
            ("Running terminals", "\(limits.server.active) of \(limits.server.limit)"),
            ("Active per creator", "\(limits.activePerCreator)"),
            ("Agent terminals per creator", "\(limits.agentPerCreator)"),
            ("Creates per minute (per creator)", "\(limits.createsPerMinute)"),
            ("Creates per minute (server)", "\(limits.serverCreatesPerMinute)"),
            ("Observers per terminal", "\(limits.observersPerTerminal)"),
        ]
    }
}
#endif
