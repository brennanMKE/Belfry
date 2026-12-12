// PairingView.swift

import BelfryAppKit
import BelfryProtocol
import SwiftUI

/// While shown, the server's pairing window is open (opened here if it wasn't) and its requests
/// are watched, so a new one appears by itself. A device pairing by PIN gets the PIN shown large
/// (a new one replaces it); each code request must match the other device's screen before it is
/// approved.
struct PairingView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair a Device").font(.title2.bold())
            if let pairing = model.pairing {
                if pairing.open {
                    HStack(spacing: 6) {
                        Text("Pairing is open.")
                        if let expires = pairing.expiresAt {
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(PairingDisplay.remaining(until: expires, now: context.date)).monospacedDigit()
                            }
                        }
                    }
                    Text("On the other device, choose this Mac in Belfry. A PIN to type there shows here.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let pin = pairing.pin {
                        PINBox(pairing: pin)
                    }
                    if pairing.requests.isEmpty && pairing.pin == nil {
                        HStack { ProgressView().controlSize(.small); Text("Waiting for a device…") }
                    } else {
                        ForEach(pairing.requests) { request in
                            RequestRow(request: request, model: model, isDefault: request.id == pairing.requests.first?.id)
                        }
                    }
                } else {
                    Text("Pairing is closed.").foregroundStyle(.secondary)
                    Button("Open Pairing") { model.startPairing(mayOpen: true) }
                        .disabled(model.readOnly)
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Opening pairing…") }
            }
            if let notice = model.pairingNotice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(.green)
            }
            if let error = model.lastError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
        }
        .padding(20)
        .frame(width: 460, alignment: .topLeading)
    }
}

/// The PIN to type on the device, large, with who asks and the tries left.
private struct PINBox: View {
    let pairing: LocalPINPairing

    var body: some View {
        GroupBox {
            VStack(spacing: 10) {
                Text("\(pairing.deviceName) wants to pair").font(.headline)
                Text(PairingDisplay.pin(pairing.pin))
                    .font(.system(size: 64, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("PIN \(PairingDisplay.pin(pairing.pin))")
                Text(PairingDisplay.pinCaption(pairing))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(6)
        }
    }
}

private struct RequestRow: View {
    let request: LocalPairingRequest
    let model: AppModel
    /// One Approve answers Return: the first request's.
    let isDefault: Bool

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(request.deviceName).font(.headline)
                Text(PairingDisplay.code(request.code))
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Code \(request.code.map(String.init).joined(separator: " "))")
                Text("Approve only if the other device shows the same code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Reject", role: .destructive) { Task { await model.reject(request) } }
                    Button("Approve") { Task { await model.confirm(request) } }
                        .keyboardShortcut(isDefault ? .defaultAction : nil)
                }
            }
            .padding(6)
        }
    }
}
