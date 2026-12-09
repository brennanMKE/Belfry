// BelfryApp.swift

import AppKit
import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import SwiftUI
import os

@main
struct BelfryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        // build.sh's load check: dyld has loaded and validated every linked framework by now.
        if CommandLine.arguments.contains("--load-check") { exit(0) }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model, windows: delegate.windows)
        } label: {
            MenuBarLabel(model: delegate.model)
        }
    }
}

/// Opens the Status window at the first launch and when the user opens the app (from Finder,
/// Spotlight, the Dock or `belfry app open`), not for a login item or Sparkle's relaunch; shows
/// the window a `belfry://open/<window>` URL names.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Read before the model starts: its first status read records the build (`UpdateHandoff`).
    private let lastBuild = DefaultsHandoffStore().lastBuild
    private let launchStore = DefaultsLaunchStateStore()
    let model = AppModel(readOnly: AppDelegate.readOnly)
    private(set) lazy var windows = AppWindows(model: model)
    private lazy var urlSchemes = AppLink.schemes(info: Bundle.main.infoDictionary ?? [:])
    /// Windows asked for by URLs that arrived before launching finished (a launch to open a
    /// URL delivers it first), shown once it has.
    private var pendingLinks: [(AppWindowKind, String)] = []
    private var finishedLaunching = false
    private static let logger = Logger(subsystem: AppVariant.current.bundleIdentifier, category: "app")

    /// `--ui-check`, and in debug builds `--read-only`: nothing is opened, closed, started,
    /// stopped, handed off, asked or posted.
    static var readOnly: Bool {
        #if DEBUG
        UICheck.requested(CommandLine.arguments) || CommandLine.arguments.contains("--read-only")
        #else
        UICheck.requested(CommandLine.arguments)
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if UICheck.requested(CommandLine.arguments) {
            runUICheck()
            return
        }
        #endif
        finishedLaunching = true
        let launch = launchContext(notification, openedURL: !pendingLinks.isEmpty)
        Self.logger.info("launch: first=\(launch.firstLaunch) open=\(launch.openApplicationEvent) loginItem=\(launch.launchedAsLoginItem) update=\(launch.relaunchedAfterUpdate) action=\(launch.launchedForAction)")
        #if DEBUG
        if CommandLine.arguments.contains("--read-only") {
            print("launch: first=\(launch.firstLaunch) open=\(launch.openApplicationEvent) loginItem=\(launch.launchedAsLoginItem) update=\(launch.relaunchedAfterUpdate) action=\(launch.launchedForAction) showsStatus=\(launch.showsStatus)")
            fflush(stdout)
        }
        #endif
        if !Self.readOnly { launchStore.setLaunched() }
        if launch.showsStatus { windows.show(.status) }
        let links = pendingLinks
        pendingLinks.removeAll()
        for (kind, url) in links { show(kind, url: url) }
    }

    /// From the launch's Apple Event: "open application" (and whether as a login item), or a URL.
    private func launchContext(_ notification: Notification, openedURL: Bool) -> LaunchContext {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let openApplication = event?.eventClass == AEEventClass(kCoreEventClass) && event?.eventID == AEEventID(kAEOpenApplication)
        let loginItem = openApplication
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        let openURL = event?.eventClass == AEEventClass(kInternetEventClass) && event?.eventID == AEEventID(kAEGetURL)
        let fromNotification = notification.userInfo?[NSApplication.launchUserNotificationUserInfoKey] != nil
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return LaunchContext(firstLaunch: !launchStore.hasLaunched, openApplicationEvent: openApplication,
                             launchedAsLoginItem: loginItem,
                             relaunchedAfterUpdate: UpdateRelaunch.consume(store: launchStore, lastBuild: lastBuild, currentBuild: build),
                             launchedForAction: openedURL || openURL || fromNotification)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        #if DEBUG
        if CommandLine.arguments.contains("--read-only") {
            Task { @MainActor in _ = await uiCheck(.status, phase: "reopen") }
            return false
        }
        #endif
        windows.show(.status)
        return false
    }

    /// `belfry app open`: `<scheme>://open/<status|pairing|devices>` with a scheme this bundle
    /// declares.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let link = AppLink(url: url, schemes: urlSchemes) else {
                Self.logger.notice("ignored a URL: \(url.absoluteString, privacy: .public)")
                #if DEBUG
                if CommandLine.arguments.contains("--read-only") { print("ignored \(url.absoluteString)"); fflush(stdout) }
                #endif
                continue
            }
            let kind = Self.windowKind(link.window)
            if finishedLaunching {
                show(kind, url: url.absoluteString)
            } else {
                pendingLinks.append((kind, url.absoluteString))
            }
        }
    }

    private func show(_ kind: AppWindowKind, url: String) {
        #if DEBUG
        if CommandLine.arguments.contains("--read-only") {
            Task { @MainActor in _ = await uiCheck(kind, phase: "url \(url)") }
            return
        }
        #endif
        windows.show(kind)
    }

    static func windowKind(_ window: AppLink.Window) -> AppWindowKind {
        switch window {
        case .status: .status
        case .pairing: .pairing
        case .devices: .devices
        }
    }

    #if DEBUG
    /// `--ui-check <status|pairing|devices|settings>`: opens the window through the menu's helper
    /// and waits (bounded) for it to become key, then hides the app so another app is frontmost
    /// (as when the menu is used) and shows the already open window again. Prints
    /// `active= key= front=` for each and exits 0 when both had the app active and the window
    /// key, 1 otherwise.
    private func runUICheck() {
        guard let check = UICheck(arguments: CommandLine.arguments) else {
            print("usage: --ui-check <\(AppWindowKind.allCases.map(\.rawValue).joined(separator: "|"))>")
            exit(64)
        }
        Task { @MainActor in
            let launch = await uiCheck(check.window, phase: "launch")
            NSApp.hide(nil)
            for _ in 0..<100 where NSApp.isActive {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let wasInactive = !NSApp.isActive
            let reshow = await uiCheck(check.window, phase: wasInactive ? "reshow" : "reshow (never inactive)")
            exit(launch.passed && reshow.passed && wasInactive ? 0 : 1)
        }
    }

    private func uiCheck(_ kind: AppWindowKind, phase: String) async -> UICheck.Result {
        let window = windows.show(kind)
        for _ in 0..<100 where !(NSApp.isActive && window.isKeyWindow) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
            && NSApp.orderedWindows.first === window
        let result = UICheck.Result(active: NSApp.isActive, key: window.isKeyWindow, front: front)
        Self.logger.notice("ui-check \(kind.rawValue, privacy: .public) \(phase, privacy: .public): \(result.line, privacy: .public)")
        print("\(kind.rawValue) \(phase): \(result.line)")
        fflush(stdout)
        return result
    }
    #endif
}

/// The menu-bar symbol (see `MenuBarIcon`), with its badge drawn into one template image.
struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let icon = model.menuBarIcon
        Image(nsImage: MenuBarImage.make(icon))
            .accessibilityLabel(icon.accessibilityLabel)
    }
}

enum MenuBarImage {
    static func make(_ icon: MenuBarIcon) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        guard let base = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: icon.accessibilityLabel)?
            .withSymbolConfiguration(config) else { return NSImage() }
        guard let name = icon.badgeSymbol,
              let badge = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 7, weight: .bold)) else {
            base.isTemplate = true
            return base
        }
        let size = NSSize(width: base.size.width + 3, height: base.size.height + 2)
        let image = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(origin: .zero, size: base.size))
            let corner = NSRect(x: size.width - badge.size.width, y: size.height - badge.size.height,
                                width: badge.size.width, height: badge.size.height)
            // A clear ring keeps the badge apart from the terminal under it.
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            NSBezierPath(ovalIn: corner.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            badge.draw(in: corner)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = icon.accessibilityLabel
        return image
    }
}

enum AppVariant {
    #if BELFRY_VARIANT_BETA
    static let current = BelfryVariant.beta
    #else
    static let current = BelfryVariant.prod
    #endif
}
