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
        // On a MacBook Air (macOS 27), AppKit's constraints pass asked the window's
        // NSHostingController for its preferredContentSize, which updated SwiftUI's graph and
        // asked for another pass, until AppKit aborted (0.1.0 and 0.2.0, issue 0142). So there
        // is no view controller: the content is a plain NSHostingView that sizes nothing, and
        // fixed-size windows follow their content's measured size on the next turn of the run
        // loop, outside layout.
        let hostingView = NSHostingView(rootView: content(kind))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.contentView = hostingView
        window.title = kind == .settings ? "\(model.variant.displayName) Settings" : "\(model.variant.displayName) \(kind.title)"
        let resizable = kind == .devices || kind == .settings
        window.styleMask = resizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable, .miniaturizable]
        switch kind {
        case .devices:
            window.contentMinSize = NSSize(width: 480, height: 320)
            window.setContentSize(NSSize(width: 640, height: 420))
        case .settings:
            window.contentMinSize = NSSize(width: 560, height: 320)
            window.contentMaxSize = NSSize(width: 560, height: 4000)
            window.setContentSize(NSSize(width: 560, height: 620))
        case .status, .pairing:
            window.setContentSize(hostingView.fittingSize)
        }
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
        case .status: AnyView(StatusView(model: model, windows: self).reportingSize { [weak self] in self?.fit(.status, to: $0) })
        case .pairing: AnyView(PairingView(model: model).reportingSize { [weak self] in self?.fit(.pairing, to: $0) })
        case .devices: AnyView(DevicesView(model: model))
        case .settings: AnyView(SettingsView(model: model))
        }
    }

    /// Resizes a fixed-size window to its content, keeping its top edge, on the next turn of the
    /// run loop so it never happens inside a layout or constraints pass.
    private func fit(_ kind: AppWindowKind, to size: CGSize) {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.windows[kind] else { return }
            let content = window.contentRect(forFrameRect: window.frame)
            let width = size.width.rounded(.up), height = size.height.rounded(.up)
            guard width > 0, height > 0,
                  abs(content.width - width) > 0.5 || abs(content.height - height) > 0.5 else { return }
            var frame = window.frameRect(forContentRect: NSRect(x: content.minX, y: content.minY, width: width, height: height))
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true)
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

private extension View {
    /// The view at its ideal height for its fixed width, with that size reported as it changes.
    func reportingSize(_ action: @escaping (CGSize) -> Void) -> some View {
        fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self, of: { $0.size }, action: action)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
