// MenuContent.swift

import AppKit
import BelfryAppKit
import SwiftUI

struct MenuContent: View {
    let model: AppModel
    let windows: AppWindows

    var body: some View {
        Text(model.variant.displayName)
        Text(model.status.summary)
        if model.origin == .byHand {
            Text("Started by hand")
        }
        if model.status.waitingPairings > 0 {
            Text(model.status.waitingPairings == 1 ? "1 pairing request waiting" : "\(model.status.waitingPairings) pairing requests waiting")
        }
        if !model.agent.isInstalled {
            Text("Not set to run at login (Settings)")
        }
        Divider()
        Button("Status…") { windows.show(.status) }
        Button("Open Web UI") { model.openWebUI() }
            .disabled(model.status.webURL == nil)
        Button("Pair a Device…") { windows.show(.pairing) }
            .disabled(model.status.report == nil)
        Button("Devices…") { windows.show(.devices) }
            .disabled(model.status.report == nil)
        Divider()
        Button("Settings…") { windows.show(.settings) }
            .keyboardShortcut(",")
        Button("Check for Updates…") { model.updater.checkForUpdates() }
            .disabled(!model.updater.isAvailable)
        Divider()
        Button("Quit \(model.variant.displayName)") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
