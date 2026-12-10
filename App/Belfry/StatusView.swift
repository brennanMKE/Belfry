// StatusView.swift

import BelfryAppKit
import SwiftUI

/// Shown at launch and on reopen: what belfry-host is doing, and the way to everything else.
struct StatusView: View {
    let model: AppModel
    let windows: AppWindows

    var body: some View {
        let status = model.statusRows
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: model.menuBarIcon.symbol)
                    .font(.system(size: 28))
                    .foregroundStyle(model.status.report == nil ? .secondary : .primary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.variant.displayName).font(.title2.bold())
                    Text(status.headline).foregroundStyle(.secondary)
                }
            }
            if !status.rows.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(Array(status.rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(row.label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            Text(row.value).textSelection(.enabled)
                        }
                    }
                }
            }
            if !model.agent.isInstalled {
                Text(model.origin == .byHand
                     ? "Started by hand: it stops when you log out. Settings can run it at login instead."
                     : "belfry-host isn't set to run at login. Turn it on in Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                ServerButtons(model: model, windows: windows)
                Spacer()
                if model.serverBusy { ProgressView().controlSize(.small) }
            }
            if let message = model.serverMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("Pair a Device…") { windows.show(.pairing) }
                    .disabled(model.status.report == nil)
                Button("Devices…") { windows.show(.devices) }
                    .disabled(model.status.report == nil)
                Button("Settings…") { windows.show(.settings) }
                Spacer()
                Button("Open Web UI") { model.openWebUI() }
                    .disabled(model.status.webURL == nil)
            }
            if let row = model.webSetupRow {
                HStack {
                    Text(row).textSelection(.enabled)
                    Spacer()
                    if model.webSetup?.code != nil {
                        Button("Copy") { model.copySetupCode() }
                    }
                    if model.offersNewSetupCode {
                        Button("New setup code") { Task { await model.newSetupCode() } }
                    }
                }
            }
            if let note = model.localOnlyWebNote {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(width: 520, alignment: .topLeading)
    }
}
