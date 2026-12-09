// MenuContent.swift

import AppKit
import SwiftUI

struct MenuContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.status.summary)
        if model.status.waitingPairings > 0 {
            Text(model.status.waitingPairings == 1 ? "1 pairing request waiting" : "\(model.status.waitingPairings) pairing requests waiting")
        }
        if !model.agent.isInstalled {
            Text("belfry-host isn't installed (Settings)")
        }
        Divider()
        Button("Open Web UI") { model.openWebUI() }
            .disabled(model.status.webURL == nil)
        Button("Pair a Device…") { show(WindowID.pairing) }
            .disabled(model.status.report == nil)
        Button("Devices…") { show(WindowID.devices) }
            .disabled(model.status.report == nil)
        Divider()
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")
        Button("Check for Updates…") { model.updater.checkForUpdates() }
            .disabled(!model.updater.isAvailable)
        Divider()
        Button("Quit \(model.variant.displayName)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func show(_ id: String) {
        openWindow(id: id)
        NSApp.activate()
    }
}
