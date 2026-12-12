// MenuBarIcon.swift

#if os(macOS)
import BelfryProtocol
import Foundation

/// The menu-bar symbol for the host's state: a terminal over a window, filled while belfry-host
/// runs, outlined with a cross when it doesn't, with a dot while the pairing window is open or
/// a request waits. Every symbol exists on macOS 15 (SF Symbols 5).
public struct MenuBarIcon: Sendable, Equatable {
    public enum Badge: Sendable, Equatable {
        case pairing
        case stopped
    }

    public let symbol: String
    public let badge: Badge?
    public let accessibilityLabel: String

    public static let runningSymbol = "apple.terminal.on.rectangle.fill"
    public static let stoppedSymbol = "apple.terminal.on.rectangle"

    public init(status: HostStatus, variant: BelfryVariant) {
        let name = variant.displayName
        switch status {
        case .unknown:
            symbol = Self.runningSymbol
            badge = nil
            accessibilityLabel = "\(name): checking"
        case .running(let report):
            symbol = Self.runningSymbol
            let pairing = report.pairing.map { $0.open || $0.waiting > 0 } ?? false
            badge = pairing ? .pairing : nil
            accessibilityLabel = pairing ? "\(name): running, pairing open" : "\(name): running"
        case .notRunning, .failed:
            symbol = Self.stoppedSymbol
            badge = .stopped
            accessibilityLabel = "\(name): not running"
        }
    }

    /// The badge's own symbol, drawn small over the top-right corner.
    public var badgeSymbol: String? {
        switch badge {
        case .pairing: "circle.fill"
        case .stopped: "xmark.circle.fill"
        case nil: nil
        }
    }
}
#endif
