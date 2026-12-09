// Updater.swift

import BelfryAppKit
import Foundation
import Sparkle

/// Sparkle, started only when the build names a feed and its public key. Until the appcasts
/// exist neither variant does, and Check for Updates stays disabled. After an update installs
/// and the app relaunches, `AppModel` hands belfry-host off to the new binary (issue 0025).
@MainActor
final class Updater {
    private let controller: SPUStandardUpdaterController?

    init(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        controller = SparkleSettings.isConfigured(info: info)
            ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            : nil
    }

    var isAvailable: Bool { controller != nil }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
