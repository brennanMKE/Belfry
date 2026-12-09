// BelfryApp.swift

import AppKit
import BelfryAppKit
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

/// Opens the Status window at launch and when the app is opened again from Finder or Spotlight
/// while it runs (an LSUIElement app otherwise shows nothing).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel(readOnly: UICheck.requested(CommandLine.arguments))
    private(set) lazy var windows = AppWindows(model: model)
    private static let logger = Logger(subsystem: AppVariant.current.bundleIdentifier, category: "app")

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if UICheck.requested(CommandLine.arguments) {
            runUICheck()
            return
        }
        #endif
        windows.show(.status)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windows.show(.status)
        return false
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
