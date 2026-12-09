// DevicesView.swift

import BelfryAppKit
import BelfryProtocol
import SwiftUI

struct DevicesView: View {
    let model: AppModel
    @State private var unpairing: LocalDevice?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.devices.isEmpty {
                ContentUnavailableView("No Paired Devices", systemImage: "laptopcomputer.and.iphone",
                                       description: Text("Use Pair a Device… to add one."))
            } else {
                List(model.devices, id: \.keyHash) { device in
                    DeviceRow(device: device, model: model) { unpairing = device }
                }
            }
            if let error = model.lastError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
        }
        .padding()
        .frame(minWidth: 480, minHeight: 320)
        .task { await model.loadDevices() }
        .confirmationDialog("Unpair \(unpairing?.name ?? "")?", isPresented: Binding(
            get: { unpairing != nil }, set: { if !$0 { unpairing = nil } })) {
            Button("Unpair", role: .destructive) {
                if let device = unpairing { Task { await model.unpair(device) } }
            }
        } message: {
            Text("It can't reach this Mac until it pairs again.")
        }
    }
}

private struct DeviceRow: View {
    let device: LocalDevice
    let model: AppModel
    let unpair: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(device.name).font(.headline)
                Spacer()
                Button("Unpair…", role: .destructive, action: unpair)
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
            ForEach(DevicePermissionOption.all, id: \.name) { option in
                Toggle(option.title, isOn: Binding(
                    get: { device.permissions.contains(option.name) },
                    set: { on in Task { await model.setPermission(option.name, on: on, for: device) } }))
                    .toggleStyle(.checkbox)
            }
        }
        .padding(.vertical, 4)
    }

    private var detail: String {
        var text = "Paired \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))"
        if let last = device.lastConnectedAt { text += " · last connected \(last.formatted(.relative(presentation: .named)))" }
        return text
    }
}
