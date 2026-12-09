// BelfryApp.swift

import BelfryAppKit
import BelfryProtocol
import SwiftUI

@main
struct BelfryApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: AppVariant.current == .beta ? "bell.badge" : "bell")
                .accessibilityLabel(AppVariant.current.displayName)
        }
        Window("Pair a Device", id: WindowID.pairing) {
            PairingView(model: model)
        }
        .windowResizability(.contentSize)
        Window("Devices", id: WindowID.devices) {
            DevicesView(model: model)
        }
        Settings {
            SettingsView(model: model)
        }
    }
}

enum WindowID {
    static let pairing = "pairing"
    static let devices = "devices"
}

enum AppVariant {
    #if BELFRY_VARIANT_BETA
    static let current = BelfryVariant.beta
    #else
    static let current = BelfryVariant.prod
    #endif
}
