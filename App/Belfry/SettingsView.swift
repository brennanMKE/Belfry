// SettingsView.swift

import AppKit
import BelfryAppKit
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @State private var confirmingLegacyRemoval = false

    var body: some View {
        Form {
            Section("belfry-host") {
                Toggle("Run belfry-host at login", isOn: Binding(
                    get: { model.agent.isInstalled },
                    set: { on in
                        if on { requestInstall() } else { Task { await model.uninstall() } }
                    }))
                    .disabled(model.agent.busy)
                LabeledContent("Agent", value: registrationText)
                if model.agent.registration == .requiresApproval {
                    Button("Allow in Login Items…") { LaunchAgentService.openLoginItemsSettings() }
                }
                if let error = model.agent.lastError {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
                LabeledContent("Status", value: model.status.summary)
                LabeledContent("Data", value: model.layout.dataFolder.path)
                LabeledContent("Socket", value: model.layout.socketPath)
                LabeledContent("Tailnet share") {
                    HStack {
                        Text(model.layout.tailscaleServeCommand).font(.caption.monospaced()).textSelection(.enabled)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.layout.tailscaleServeCommand, forType: .string)
                        }
                    }
                }
            }
            Section("Limits") {
                if let limits = model.status.report?.limits {
                    ForEach(LimitRows.rows(limits), id: \.label) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                } else {
                    Text("Shown while belfry-host runs.").foregroundStyle(.secondary)
                }
            }
            Section("Updates") {
                Text(model.updater.isAvailable ? "Checks for updates automatically."
                     : "Updates aren't configured for this build.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .confirmationDialog("Remove the belfry-host that install-agent.sh installed?", isPresented: $confirmingLegacyRemoval) {
            Button("Remove and Install", role: .destructive) { Task { await model.install(removingLegacyAgent: true) } }
        } message: {
            Text(legacyMessage)
        }
    }

    private var registrationText: String {
        switch model.agent.registration {
        case .enabled: "Installed"
        case .requiresApproval: "Waiting for approval in Login Items"
        case .notRegistered: "Not installed"
        case .notFound: "Missing from this build"
        }
    }

    private var legacyMessage: String {
        let shells = switch model.legacyTerminals {
        case .some(0): "It serves no terminals."
        case .some(1): "Stopping it ends the 1 terminal it serves."
        case .some(let count): "Stopping it ends the \(count) terminals it serves."
        case .none: "Stopping it ends any terminals it serves."
        }
        return "It uses the same ports. \(shells) Passkeys and paired devices move to the app's data folder."
    }

    private func requestInstall() {
        Task {
            await model.refreshLegacyTerminals()
            if model.agent.installPlan().contains(where: { if case .removeLegacyAgent = $0 { true } else { false } }) {
                confirmingLegacyRemoval = true
            } else {
                await model.install(removingLegacyAgent: false)
            }
        }
    }
}
