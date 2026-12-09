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
        ServerButtons(model: model, windows: windows)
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

/// Start, Stop and Restart Server, for the menu and the Status window.
struct ServerButtons: View {
    let model: AppModel
    let windows: AppWindows

    var body: some View {
        let running = model.status.report != nil
        Button("Start Server") { ServerCommands.start(model, windows: windows) }
            .disabled(running || model.serverBusy || model.readOnly)
        Button("Stop Server…") { ServerCommands.stop(model) }
            .disabled(!running || model.serverBusy || model.readOnly)
        Button("Restart Server") { ServerCommands.restart(model) }
            .disabled(!running || model.serverBusy || model.readOnly)
            .help("Restarts belfry-host in place, keeping every shell")
    }
}
