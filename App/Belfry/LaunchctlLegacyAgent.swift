// LaunchctlLegacyAgent.swift

import BelfryAppKit
import Darwin
import Foundation

/// scripts/install-agent.sh's agent, found by its plist and removed the way that script's
/// `--uninstall` does: `launchctl bootout`, then the plist. The tailnet share stays: it forwards
/// to the same loopback port the app's prod agent serves.
struct LaunchctlLegacyAgent: LegacyAgent {
    let label: String?
    let plist: URL?

    init(layout: BelfryAppLayout) {
        label = layout.legacyAgentLabel
        plist = layout.legacyAgentPlist
    }

    var isInstalled: Bool {
        plist.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    func remove() async throws {
        guard let label, let plist else { return }
        let launchctl = Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["bootout", "gui/\(getuid())/\(label)"]
        launchctl.standardOutput = FileHandle.nullDevice
        launchctl.standardError = FileHandle.nullDevice
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            launchctl.terminationHandler = { _ in continuation.resume() }
            do { try launchctl.run() } catch { continuation.resume(throwing: error) }
        }
        // A non-zero status is an agent that wasn't loaded; the plist goes either way.
        try FileManager.default.removeItem(at: plist)
    }
}
