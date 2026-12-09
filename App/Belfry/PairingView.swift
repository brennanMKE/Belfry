// PairingView.swift

import BelfryProtocol
import SwiftUI

/// Opens the pairing window while shown; each request's code must match the other device's
/// screen before it is confirmed.
struct PairingView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair a Device").font(.title2.bold())
            if let pairing = model.pairing, pairing.open {
                if let expires = pairing.expiresAt {
                    Text("Open until \(expires.formatted(date: .omitted, time: .standard)). In the other device's Belfry, choose this Mac.")
                        .foregroundStyle(.secondary)
                }
                if pairing.requests.isEmpty {
                    HStack { ProgressView().controlSize(.small); Text("Waiting for a device…") }
                } else {
                    ForEach(pairing.requests) { request in
                        RequestRow(request: request, model: model)
                    }
                }
            } else {
                Text("The pairing window is closed.").foregroundStyle(.secondary)
                Button("Open Pairing Window") { model.startPairing() }
            }
            if let error = model.lastError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
        }
        .padding(20)
        .frame(minWidth: 420, alignment: .topLeading)
        .onAppear { model.startPairing() }
        .onDisappear { model.stopPairing() }
    }
}

private struct RequestRow: View {
    let request: LocalPairingRequest
    let model: AppModel

    var body: some View {
        GroupBox {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.deviceName).font(.headline)
                    Text("Confirm only if the other screen shows the same code.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(request.code).font(.system(.title, design: .monospaced).bold()).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Reject", role: .destructive) { Task { await model.reject(request) } }
                Button("Confirm") { Task { await model.confirm(request) } }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
