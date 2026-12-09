// PairingNotifications.swift

import BelfryProtocol
import Foundation
import os

/// One pairing request as a notification: who asks and the code to compare, with Approve and
/// Reject. Its identifier is the request's id.
public struct PairingNotification: Sendable, Equatable {
    public static let category = "belfry.pairing-request"
    public static let approveAction = "belfry.pairing.approve"
    public static let rejectAction = "belfry.pairing.reject"

    public let request: LocalPairingRequest
    public let title: String
    public let body: String

    public init(request: LocalPairingRequest, variant: BelfryVariant) {
        self.request = request
        title = "\(variant.displayName): pairing request"
        body = "\(request.deviceName) wants to pair. Code \(PairingDisplay.code(request.code)). Approve only if the other device shows the same code."
    }

    public var identifier: String { request.id }

    /// What the notification carries, so an action answers the request without asking again.
    public var userInfo: [String: String] {
        ["id": request.id, "deviceName": request.deviceName, "keyHash": request.keyHash, "code": request.code]
    }

    public static func request(userInfo: [AnyHashable: Any]) -> LocalPairingRequest? {
        guard let id = userInfo["id"] as? String, let name = userInfo["deviceName"] as? String,
              let keyHash = userInfo["keyHash"] as? String, let code = userInfo["code"] as? String else { return nil }
        return LocalPairingRequest(id: id, deviceName: name, keyHash: keyHash, code: code)
    }

    /// What a click on the notification or one of its buttons does.
    public enum Response: Sendable, Equatable {
        case approve(LocalPairingRequest)
        case reject(LocalPairingRequest)
        /// The notification itself: show the Pairing window.
        case show
    }

    public static func response(action: String, userInfo: [AnyHashable: Any]) -> Response {
        guard let request = request(userInfo: userInfo) else { return .show }
        switch action {
        case approveAction: return .approve(request)
        case rejectAction: return .reject(request)
        default: return .show
        }
    }
}

/// The app's notification center: UNUserNotificationCenter in the app, a fake in tests and a
/// no-op in read-only checks, so nothing but the real app ever posts or asks.
@MainActor
public protocol PairingNotificationCenter: AnyObject {
    /// Asks the user for permission (alerts and sounds); false when refused or unavailable.
    func requestAuthorization() async -> Bool
    func post(_ notification: PairingNotification) async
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

/// Posts one notification per waiting pairing request while the Pairing window isn't in front,
/// and takes each away once its request is gone (approved, rejected, expired or the window
/// closed). A request seen in the window, or already notified, never gets one later.
@MainActor
public final class PairingNotifier {
    private let center: any PairingNotificationCenter
    private let permission: any NotificationPermissionStore
    private let variant: BelfryVariant
    /// Request ids notified or seen in the window; pruned to the waiting ones.
    public private(set) var handled: Set<String> = []
    /// Notifications on screen (as far as the app knows).
    public private(set) var shown: Set<String> = []
    private static let logger = Logger(subsystem: "co.sstools.Belfry", category: "notifications")

    public init(center: any PairingNotificationCenter, permission: any NotificationPermissionStore, variant: BelfryVariant) {
        self.center = center
        self.permission = permission
        self.variant = variant
    }

    public struct Plan: Sendable, Equatable {
        public var post: [LocalPairingRequest]
        public var remove: [String]
    }

    /// `requests` are the waiting ones; `windowFrontmost` is the Pairing window being key in
    /// the active app.
    public static func plan(requests: [LocalPairingRequest], handled: Set<String>, shown: Set<String>,
                            windowFrontmost: Bool) -> Plan {
        let waiting = Set(requests.map(\.id))
        let remove = shown.filter { windowFrontmost || !waiting.contains($0) }.sorted()
        let post = windowFrontmost ? [] : requests.filter { !handled.contains($0.id) }
        return Plan(post: post, remove: remove)
    }

    public func update(requests: [LocalPairingRequest], windowFrontmost: Bool) async {
        let plan = Self.plan(requests: requests, handled: handled, shown: shown, windowFrontmost: windowFrontmost)
        if !plan.remove.isEmpty {
            center.remove(identifiers: plan.remove)
            shown.subtract(plan.remove)
        }
        handled = Set(requests.map(\.id))
        for request in plan.post {
            shown.insert(request.id)
            await center.post(PairingNotification(request: request, variant: variant))
            Self.logger.info("notified pairing request \(request.id, privacy: .public)")
        }
    }

    /// The request was answered from a notification or the window.
    public func answered(_ id: String) {
        handled.insert(id)
        if shown.remove(id) != nil { center.remove(identifiers: [id]) }
    }

    /// Asks for permission the first time pairing is opened from the app; never again after.
    public func requestPermissionOnce() async {
        guard !permission.askedForPermission else { return }
        permission.setAskedForPermission()
        let granted = await center.requestAuthorization()
        Self.logger.notice("notification permission \(granted ? "granted" : "not granted", privacy: .public)")
    }
}
