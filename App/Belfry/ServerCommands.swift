// ServerCommands.swift

import AppKit
import BelfryAppKit

/// Start, Stop and Restart Server from the menu and the Status window. Stop asks first (an
/// alert, which works from the menu too) whenever shells would end.
@MainActor
enum ServerCommands {
    static func start(_ model: AppModel, windows: AppWindows) {
        Task {
            await model.startServer()
            if model.status.report == nil, model.serverMessage != nil { windows.show(.status) }
        }
    }

    static func stop(_ model: AppModel) {
        Task {
            guard let plan = await model.stopPlan(), let pid = model.status.report?.pid else { return }
            switch plan {
            case .stopNow:
                await model.stopServer(pid: pid)
            case .confirm(let title, let message, let button):
                NSApp.activate()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = title
                alert.informativeText = message
                alert.addButton(withTitle: button).hasDestructiveAction = true
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                await model.stopServer(pid: pid)
            case .refuse(let reason):
                model.serverMessage = reason
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = "The server can't be stopped from here"
                alert.informativeText = reason
                alert.runModal()
            }
        }
    }

    static func restart(_ model: AppModel) {
        Task { await model.restartServer() }
    }
}
