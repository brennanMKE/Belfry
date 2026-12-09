// Notifications.swift

import AppKit
import BelfryAppKit
import UserNotifications
import os

/// Pairing requests in Notification Center, with Approve and Reject. Only the real app makes
/// one; read-only checks use `NoNotifications`, so they never ask or post.
@MainActor
final class UserNotificationCenter: NSObject, PairingNotificationCenter, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    /// Approve, Reject or a click, handed to the model.
    var onResponse: ((PairingNotification.Response) -> Void)?
    private static let logger = Logger(subsystem: AppVariant.current.bundleIdentifier, category: "notifications")

    /// Registers the category and becomes the delegate (so a response that launched the app
    /// arrives); neither asks for permission.
    override init() {
        super.init()
        center.delegate = self
        let approve = UNNotificationAction(identifier: PairingNotification.approveAction, title: "Approve",
                                           options: [.authenticationRequired])
        let reject = UNNotificationAction(identifier: PairingNotification.rejectAction, title: "Reject",
                                          options: [.destructive])
        center.setNotificationCategories([UNNotificationCategory(identifier: PairingNotification.category,
                                                                 actions: [approve, reject], intentIdentifiers: [])])
    }

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func post(_ notification: PairingNotification) async {
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.categoryIdentifier = PairingNotification.category
        content.userInfo = notification.userInfo
        content.sound = .default
        content.interruptionLevel = settings.timeSensitiveSetting == .enabled ? .timeSensitive : .active
        do {
            try await center.add(UNNotificationRequest(identifier: notification.identifier, content: content, trigger: nil))
        } catch {
            Self.logger.error("couldn't post a pairing notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    func remove(identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let answer = PairingNotification.response(action: response.actionIdentifier,
                                                  userInfo: response.notification.request.content.userInfo)
        await MainActor.run {
            onResponse?(answer)
        }
    }
}

/// Read-only checks (`--ui-check`, `--read-only`): never asks, never posts.
@MainActor
final class NoNotifications: PairingNotificationCenter {
    func requestAuthorization() async -> Bool { false }
    func post(_ notification: PairingNotification) async {}
    func remove(identifiers: [String]) {}
}
