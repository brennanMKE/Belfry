// AppWindows.swift

import AppKit
import BelfryAppKit
import SwiftUI
import os

/// The one way every window opens (menu items, a reopen from Finder, `--ui-check`): activates
/// the app, which as a menu-bar (LSUIElement) app isn't active when its menu is used, then
/// brings the window forward, making it or reusing the open one.
@MainActor
final class AppWindows: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var windows: [AppWindowKind: NSWindow] = [:]
    private static let logger = Logger(subsystem: AppVariant.current.bundleIdentifier, category: "windows")

    init(model: AppModel) {
        self.model = model
        super.init()
        model.pairingWindowFrontmost = { [weak self] in self?.isFrontmost(.pairing) ?? false }
        model.showWindow = { [weak self] kind in self?.show(kind) }
    }

    func isFrontmost(_ kind: AppWindowKind) -> Bool {
        guard let window = windows[kind] else { return false }
        return NSApp.isActive && window.isVisible && window.isKeyWindow
    }

    @discardableResult
    func show(_ kind: AppWindowKind) -> NSWindow {
        let window = windows[kind] ?? make(kind)
        let appearing = !window.isVisible
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        if appearing { model.windowAppeared(kind) }
        // Cooperative activation can be declined when another app is frontmost; a click in our
        // menu is the user asking for us, so insist once.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !NSApp.isActive, window.isVisible else { return }
            Self.logger.notice("activation declined; activating again for \(kind.rawValue, privacy: .public)")
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(200))
            guard !NSApp.isActive, window.isVisible else { return }
            Self.logger.notice("activation declined twice; forcing it for \(kind.rawValue, privacy: .public)")
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        return window
    }

    private func make(_ kind: AppWindowKind) -> NSWindow {
        let controller = NSHostingController(rootView: content(kind))
        controller.sizingOptions = [.preferredContentSize]
        // On a display with a camera housing, the window's safe-area insets change as it resizes
        // to fit its content, which changes the content's size again: AppKit aborts the launch
        // after too many constraint passes (0.1.0 on a MacBook Air). These windows draw nothing
        // under the title bar, so they take no safe area.
        controller.safeAreaRegions = []
        let window = NSWindow(contentViewController: controller)
        window.title = kind == .settings ? "\(model.variant.displayName) Settings" : "\(model.variant.displayName) \(kind.title)"
        window.styleMask = kind == .devices ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("belfry.\(kind.rawValue)")
        windows[kind] = window
        return window
    }

    private func content(_ kind: AppWindowKind) -> AnyView {
        switch kind {
        case .status: AnyView(StatusView(model: model, windows: self))
        case .pairing: AnyView(PairingView(model: model))
        case .devices: AnyView(DevicesView(model: model))
        case .settings: AnyView(SettingsView(model: model))
        }
    }

    /// The Pairing window in front takes the PIN notification away.
    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, windows[.pairing] === window,
              model.notifier.shownPIN != nil else { return }
        Task {
            await model.notifier.updatePIN(model.pairing?.pin, windowFrontmost: isFrontmost(.pairing),
                                           screenLocked: model.screenLocked())
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let kind = windows.first(where: { $0.value === window })?.key else { return }
        model.windowClosed(kind)
    }
}
