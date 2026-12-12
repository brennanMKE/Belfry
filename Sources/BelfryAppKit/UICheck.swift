// UICheck.swift

#if os(macOS)
import Foundation

/// Belfry.app's windows, each opened by the same helper from the menu, a reopen or `--ui-check`.
public enum AppWindowKind: String, Sendable, CaseIterable {
    case status
    case pairing
    case devices
    case settings

    public var title: String {
        switch self {
        case .status: "Status"
        case .pairing: "Pair a Device"
        case .devices: "Devices"
        case .settings: "Settings"
        }
    }
}

/// Debug builds' `--ui-check <window>`: opens the window, reports whether it came to the front
/// and exits. Read-only: the app opens no pairing window and hands nothing off in this mode.
public struct UICheck: Sendable, Equatable {
    public let window: AppWindowKind

    /// Nil without `--ui-check`; a name that isn't a window is nil too (the caller reports it).
    public init?(arguments: [String]) {
        guard let index = arguments.firstIndex(of: "--ui-check"), index + 1 < arguments.count,
              let window = AppWindowKind(rawValue: arguments[index + 1]) else { return nil }
        self.window = window
    }

    public static func requested(_ arguments: [String]) -> Bool { arguments.contains("--ui-check") }

    public struct Result: Sendable, Equatable {
        public let active: Bool
        public let key: Bool
        public let front: Bool

        public init(active: Bool, key: Bool, front: Bool) {
            self.active = active
            self.key = key
            self.front = front
        }

        public var line: String { "active=\(active) key=\(key) front=\(front)" }
        public var passed: Bool { active && key }
        public var exitStatus: Int32 { passed ? 0 : 1 }
    }
}
#endif
