// LaunchWindow.swift

#if os(macOS)
import Foundation

/// How this launch began, as far as the app can tell.
public struct LaunchContext: Sendable, Equatable {
    /// No launch of this app (this defaults domain) has finished before.
    public var firstLaunch: Bool
    /// The launch Apple Event was "open application" (Finder, Spotlight, the Dock, `open`).
    public var openApplicationEvent: Bool
    /// That event says the app was launched as a login item (`keyAELaunchedAsLogInItem`).
    public var launchedAsLoginItem: Bool
    /// Sparkle relaunched it after an update (`UpdateRelaunch`), or the build changed since the
    /// last launch.
    public var relaunchedAfterUpdate: Bool
    /// Launched to open a URL or answer a notification: that shows its own window.
    public var launchedForAction: Bool

    public init(firstLaunch: Bool, openApplicationEvent: Bool, launchedAsLoginItem: Bool, relaunchedAfterUpdate: Bool,
                launchedForAction: Bool) {
        self.firstLaunch = firstLaunch
        self.openApplicationEvent = openApplicationEvent
        self.launchedAsLoginItem = launchedAsLoginItem
        self.relaunchedAfterUpdate = relaunchedAfterUpdate
        self.launchedForAction = launchedForAction
    }

    /// Whether the Status window opens at launch: at the first launch ever and when the user
    /// opened the app, never for a login item, a relaunch after an update or a launch that
    /// opens another window. When the launch can't be told apart, nothing shows. (A reopen
    /// while running always shows it; that is `applicationShouldHandleReopen`.)
    public var showsStatus: Bool {
        if launchedAsLoginItem || relaunchedAfterUpdate || launchedForAction { return false }
        return firstLaunch || openApplicationEvent
    }
}

/// The flags behind `LaunchContext` that outlive a launch.
public protocol LaunchStateStore: Sendable {
    var hasLaunched: Bool { get }
    func setLaunched()
    /// When Sparkle last said it was about to relaunch the app.
    var updateRelaunchRequestedAt: Date? { get }
    func setUpdateRelaunchRequested(at date: Date?)
}

public struct DefaultsLaunchStateStore: LaunchStateStore, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var hasLaunched: Bool { defaults.bool(forKey: "hasLaunched") }
    public func setLaunched() { defaults.set(true, forKey: "hasLaunched") }
    public var updateRelaunchRequestedAt: Date? { defaults.object(forKey: "updateRelaunchRequestedAt") as? Date }
    public func setUpdateRelaunchRequested(at date: Date?) { defaults.set(date, forKey: "updateRelaunchRequestedAt") }
}

/// Sparkle's relaunch, told apart from the user's launch by a flag written just before it.
public enum UpdateRelaunch {
    /// A flag older than this is a relaunch that never happened, not this launch.
    public static let freshness: TimeInterval = 600

    /// Called from Sparkle's `updaterWillRelaunchApplication`.
    public static func willRelaunch(store: any LaunchStateStore, now: Date = Date()) {
        store.setUpdateRelaunchRequested(at: now)
    }

    /// Reads and clears the flag at launch. `lastBuild` is the build that last saw the host
    /// (`UpdateHandoff`); a different build launching counts as an update too.
    public static func consume(store: any LaunchStateStore, lastBuild: String?, currentBuild: String,
                               now: Date = Date()) -> Bool {
        let requested = store.updateRelaunchRequestedAt
        if requested != nil { store.setUpdateRelaunchRequested(at: nil) }
        if let requested, now.timeIntervalSince(requested) < freshness, now >= requested { return true }
        if let lastBuild, lastBuild != currentBuild { return true }
        return false
    }
}
#endif
