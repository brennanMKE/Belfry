// PromptAlertText.swift

import BelfryProtocol

/// The words for `LocalPromptAlerts`, shared by the CLI and Belfry.app.
public enum PromptAlertText {
    public static func state(_ alerts: LocalPromptAlerts) -> String {
        guard alerts.enabled else { return "off" }
        return switch alerts.watcher {
        case .running: "on"
        case .notInstalled: "on, but promptwatch isn't installed"
        case .off, .failed, .unknown: "on, but promptwatch isn't working"
        }
    }
}
