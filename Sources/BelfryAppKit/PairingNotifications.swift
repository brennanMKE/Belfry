// PairingNotifications.swift

#if os(macOS)
import BelfryProtocol
import Foundation
import os

/// A device pairing by PIN (issue 0101) as a notification: "<device> wants to pair: 1234". With
/// the screen locked the PIN is left out ("open Pair a Device to see the PIN"), so it never shows on the lock
/// screen. No actions: a click opens the Pair a Device window, which shows the PIN.
public struct PINNotification: Sendable, Equatable {
    public static let category = "belfry.pairing-pin"

    public let pairing: LocalPINPairing
    /// False when posted with the screen locked: the body has no PIN.
    public let showsPIN: Bool
    public let title: String
    public let body: String

    public init(pairing: LocalPINPairing, variant: BelfryVariant, screenLocked: Bool) {
        self.pairing = pairing
        showsPIN = !screenLocked
        title = "\(variant.displayName): Pair a Device"
        let name = DisplayText.oneLine(pairing.deviceName)
        body = screenLocked
            ? "\(name) wants to pair. Open Pair a Device to see the PIN."
            : "\(name) wants to pair: \(pairing.pin)"
    }

    /// One per pairing: a new PIN replaces the notification in place.
    public var identifier: String { "pin-\(pairing.id)" }

    /// Carries no PIN: a click only shows the window.
    public var userInfo: [String: String] { ["pinPairing": pairing.id] }
}

/// The app's notification center: UNUserNotificationCenter in the app, a fake in tests and a
/// no-op in read-only checks, so nothing but the real app ever posts or asks.
@MainActor
public protocol PairingNotificationCenter: AnyObject {
    /// Asks the user for permission (alerts and sounds); false when refused or unavailable.
    func requestAuthorization() async -> Bool
    /// Posts or replaces (same identifier) a PIN notification; `silently` for a replacement that
    /// only hides the PIN.
    func post(_ notification: PINNotification, silently: Bool) async
    func remove(identifiers: [String])
}

/// Remembers whether permission was asked, so it is asked once.
public protocol NotificationPermissionStore: Sendable {
    var askedForPermission: Bool { get }
    func setAskedForPermission()
}

public struct DefaultsNotificationPermissionStore: NotificationPermissionStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "askedForNotificationPermission"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var askedForPermission: Bool { defaults.bool(forKey: key) }
    public func setAskedForPermission() { defaults.set(true, forKey: key) }
}

/// Posts a notification for a device pairing by PIN while the Pairing window isn't in front, and
/// takes it away once the pairing ends, the window closes or the Pairing window comes to the
/// front. A pairing seen in the window, or already notified, never gets one later.
@MainActor
public final class PairingNotifier {
    private let center: any PairingNotificationCenter
    private let permission: any NotificationPermissionStore
    private let variant: BelfryVariant
    /// The PIN notification on screen, if any.
    public private(set) var shownPIN: PINNotification?
    /// PIN pairings seen in the window or notified; a later PIN for one is notified only if a
    /// notification of it is still up (to replace it).
    public private(set) var handledPINs: Set<String> = []
    private static let logger = Logger(subsystem: "co.sstools.Belfry", category: "notifications")

    public init(center: any PairingNotificationCenter, permission: any NotificationPermissionStore, variant: BelfryVariant) {
        self.center = center
        self.permission = permission
        self.variant = variant
    }

    /// What to do with the PIN notification.
    public enum PINPlan: Sendable, Equatable {
        case keep
        /// Post, or replace the one up (same identifier); `silently` when it only hides the PIN.
        case post(PINNotification, silently: Bool)
        case remove(String)
    }

    /// `pin` is the PIN pairing under way (nil when none or the window closed). A notification
    /// goes up for a new pairing while the window isn't in front, is replaced when the PIN
    /// changes, loses its PIN when the screen locks, and goes when the pairing ends or the window
    /// comes to the front. Tries left don't re-notify.
    public static func pinPlan(pin: LocalPINPairing?, shown: PINNotification?, handled: Set<String>, windowFrontmost: Bool,
                               screenLocked: Bool, variant: BelfryVariant) -> PINPlan {
        guard let pin, !windowFrontmost else { return shown.map { .remove($0.identifier) } ?? .keep }
        if let shown, shown.pairing.id != pin.id { return .remove(shown.identifier) }
        if let shown {
            if shown.pairing.pin != pin.pin {
                return .post(PINNotification(pairing: pin, variant: variant, screenLocked: screenLocked), silently: false)
            }
            if shown.showsPIN && screenLocked {
                return .post(PINNotification(pairing: pin, variant: variant, screenLocked: true), silently: true)
            }
            return .keep
        }
        guard !handled.contains(pin.id) else { return .keep }
        return .post(PINNotification(pairing: pin, variant: variant, screenLocked: screenLocked), silently: false)
    }

    public func updatePIN(_ pin: LocalPINPairing?, windowFrontmost: Bool, screenLocked: Bool) async {
        var plan = Self.pinPlan(pin: pin, shown: shownPIN, handled: handledPINs, windowFrontmost: windowFrontmost,
                                screenLocked: screenLocked, variant: variant)
        if case .remove(let identifier) = plan {
            center.remove(identifiers: [identifier])
            shownPIN = nil
            plan = Self.pinPlan(pin: pin, shown: nil, handled: handledPINs, windowFrontmost: windowFrontmost,
                                screenLocked: screenLocked, variant: variant)
        }
        if let pin { handledPINs.insert(pin.id) }
        if case .post(let notification, let silently) = plan {
            shownPIN = notification
            await center.post(notification, silently: silently)
            Self.logger.info("notified PIN pairing \(notification.pairing.id, privacy: .public)")
        }
    }

    /// Asks for permission the first time pairing is opened from the app; never again after.
    public func requestPermissionOnce() async {
        guard !permission.askedForPermission else { return }
        permission.setAskedForPermission()
        let granted = await center.requestAuthorization()
        Self.logger.notice("notification permission \(granted ? "granted" : "not granted", privacy: .public)")
    }
}
#endif
