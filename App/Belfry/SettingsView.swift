// SettingsView.swift

import AppKit
import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @State private var confirmingLegacyRemoval = false
    @State private var confirmingStop: HandStartedServer?
    /// Confirmed in the first dialog, stopped once the legacy agent's dialog is answered too.
    @State private var stopping: HandStartedServer?
    @State private var cli = CLIInstallModel()
    @State private var activePerCreator = 0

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
                if model.status.report != nil, let origin = model.origin {
                    LabeledContent("Started", value: origin.description)
                }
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
            Section("Command Line") {
                CLIInstallRow(model: cli)
            }
            Section("Limits") {
                if let limits = model.status.report?.limits {
                    let editable = model.terminalLimits
                    ForEach(LimitRows.rows(limits, editingActivePerCreator: editable != nil), id: \.label) { row in
                        LabeledContent(row.label, value: row.value)
                    }
                    if let editable {
                        activePerCreatorRow(editable)
                    }
                } else {
                    Text("Shown while belfry-host runs.").foregroundStyle(.secondary)
                }
            }
            if let alerts = model.promptAlerts {
                Section("Permission Prompts") {
                    Toggle("Tell clients when macOS asks for a permission", isOn: Binding(
                        get: { alerts.enabled }, set: { value in Task { await model.setPromptAlerts(value) } }))
                        .disabled(model.readOnly)
                    Text("Paired devices that may control terminals see what is asked for and by which program. "
                         + "They can't answer it. Now: \(PromptAlertText.state(alerts)).")
                        .font(.callout).foregroundStyle(.secondary)
                    if let error = model.promptAlertsError {
                        Text(error).font(.callout).foregroundStyle(.red)
                    }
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
        .frame(maxHeight: .infinity)
        .confirmationDialog("Remove the belfry-host that install-agent.sh installed?", isPresented: $confirmingLegacyRemoval) {
            Button("Remove and Install", role: .destructive) {
                let server = stopping
                stopping = nil
                Task { await model.install(removingLegacyAgent: true, stoppingHandStarted: server) }
            }
            Button("Cancel", role: .cancel) { stopping = nil }
        } message: {
            Text(legacyMessage)
        }
        .confirmationDialog(confirmingStop?.confirmationTitle ?? "", isPresented: Binding(
            get: { confirmingStop != nil }, set: { if !$0 { confirmingStop = nil } }), presenting: confirmingStop) { server in
            Button("Stop and Start at Login", role: .destructive) { install(stopping: server) }
            Button("Cancel", role: .cancel) {}
        } message: { server in
            Text(server.confirmationMessage)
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

    private func activePerCreatorRow(_ limits: LocalTerminalLimits) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(LimitRows.activePerCreatorLabel) {
                HStack {
                    TextField(LimitRows.activePerCreatorLabel, value: $activePerCreator, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                        .onSubmit(setActivePerCreator)
                    Stepper(LimitRows.activePerCreatorLabel, value: $activePerCreator,
                            in: limits.activePerCreatorMin...limits.activePerCreatorMax)
                        .labelsHidden()
                    Button("Set", action: setActivePerCreator)
                        .disabled(model.readOnly || !LimitRows.canSet(activePerCreator, limits))
                }
            }
            Text(LimitRows.activePerCreatorNote(limits)).font(.callout).foregroundStyle(.secondary)
            if let error = model.limitsError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
        }
        .onAppear { activePerCreator = limits.activePerCreator }
        .onChange(of: limits.activePerCreator) { _, value in activePerCreator = value }
    }

    private func setActivePerCreator() {
        guard let limits = model.terminalLimits, LimitRows.canSet(activePerCreator, limits) else { return }
        let value = activePerCreator
        Task { await model.setActivePerCreator(value) }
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

    /// Asks first when installing would stop a hand-started server or remove the legacy agent;
    /// nothing is stopped, removed or registered until the user confirms.
    private func requestInstall() {
        Task {
            await model.refreshStatus()
            if let server = model.handStartedServer {
                confirmingStop = server
            } else {
                install(stopping: nil)
            }
        }
    }

    private func install(stopping server: HandStartedServer?) {
        Task {
            await model.refreshLegacyTerminals()
            if model.agent.installPlan().contains(where: { if case .removeLegacyAgent = $0 { true } else { false } }) {
                stopping = server
                confirmingLegacyRemoval = true
            } else {
                await model.install(removingLegacyAgent: false, stoppingHandStarted: server)
            }
        }
    }
}
