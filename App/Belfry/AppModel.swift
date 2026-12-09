// AppModel.swift

import AppKit
import BelfryAppKit
import BelfryCLIKit
import BelfryProtocol
import Foundation
import Observation
import os

/// The app's state: the host's status over the variant's socket, the agent's registration,
/// the pairing window and the paired devices. Nothing registers, removes or migrates except
/// from a user action in a window.
@MainActor
@Observable
final class AppModel {
    let variant = AppVariant.current
    let layout: BelfryAppLayout
    let agent: AgentManager
    let updater: Updater
    private(set) var status: HostStatus = .unknown
    private(set) var pairing: LocalPairingState?
    private(set) var devices: [LocalDevice] = []
    private(set) var legacyTerminals: Int?
    var lastError: String?

    private let client: UnixSocketLocalTierClient
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var pairingWatch: Task<Void, Never>?
    private static let logger = Logger(subsystem: AppVariant.current.bundleIdentifier, category: "app")

    init() {
        let layout = BelfryAppLayout(variant: variant)
        self.layout = layout
        client = layout.adminClient()
        agent = AgentManager(layout: layout, service: LaunchAgentService(plistName: layout.agentPlistName),
                             legacy: LaunchctlLegacyAgent(layout: layout), migration: DataMigration(layout: layout))
        updater = Updater()
        if BelfryVariant(bundleIdentifier: Bundle.main.bundleIdentifier) != variant {
            Self.logger.fault("bundle id \(Bundle.main.bundleIdentifier ?? "-", privacy: .public) doesn't match the \(self.variant.rawValue, privacy: .public) build")
        }
        polling = Task { [weak self] in
            var first = true
            while !Task.isCancelled {
                await self?.refreshStatus()
                if first {
                    first = false
                    await self?.handOffAfterUpdate()
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func refreshStatus() async {
        agent.refresh()
        let result: Result<BelfryStatusReport, any Error>
        do { result = .success(try await client.serverStatus()) } catch { result = .failure(error) }
        status = HostStatus(result, variant: variant)
    }

    /// Issue 0025's hand-off after a Sparkle update (see `UpdateHandoff`).
    private func handOffAfterUpdate() async {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let handoff = UpdateHandoff(currentBuild: build, store: DefaultsHandoffStore())
        _ = await handoff.run(client: client, agentEnabled: agent.registration == .enabled, hostRunning: status.report != nil)
    }

    func openWebUI() {
        guard let url = status.webURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Agent

    func refreshLegacyTerminals() async {
        guard let path = layout.legacySocketPath, agent.installPlan().contains(where: {
            if case .removeLegacyAgent = $0 { true } else { false }
        }) else {
            legacyTerminals = nil
            return
        }
        let legacyClient = UnixSocketLocalTierClient(socketPath: path, client: BelfryLocalAdmin.client)
        legacyTerminals = (try? await legacyClient.serverStatus())?.terminals.running
    }

    func install(removingLegacyAgent: Bool) async {
        await agent.install(removingLegacyAgent: removingLegacyAgent)
        await refreshStatus()
    }

    func uninstall() async {
        await agent.uninstall()
        await refreshStatus()
    }

    // MARK: - Pairing

    func startPairing() {
        pairingWatch?.cancel()
        pairingWatch = Task { [weak self] in
            guard let self else { return }
            do {
                pairing = try await client.openPairing(seconds: nil)
                lastError = nil
                while !Task.isCancelled, let state = pairing, state.open {
                    pairing = try await client.pairingState(waitingUnlessChangedFrom: state.requests.map(\.id))
                }
            } catch {
                if !Task.isCancelled { lastError = Self.describe(error) }
            }
        }
    }

    func stopPairing() {
        pairingWatch?.cancel()
        pairingWatch = nil
        Task {
            try? await client.closePairing()
            pairing = nil
            await refreshStatus()
        }
    }

    func confirm(_ request: LocalPairingRequest) async {
        do {
            let response = try await client.confirmPairing(request.id)
            if response.paired != nil { await loadDevices() }
            pairing = try await client.pairingState(waitingUnlessChangedFrom: nil)
        } catch {
            lastError = Self.describe(error)
        }
    }

    func reject(_ request: LocalPairingRequest) async {
        do {
            try await client.rejectPairing(request.id)
            pairing = try await client.pairingState(waitingUnlessChangedFrom: nil)
        } catch {
            lastError = Self.describe(error)
        }
    }

    // MARK: - Devices

    func loadDevices() async {
        do {
            devices = try await client.devices()
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    func setPermission(_ name: String, on: Bool, for device: LocalDevice) async {
        do {
            let updated = try await client.setDevicePermissions(
                device.keyHash, DevicePermissionOption.toggled(device.permissions, name, on: on))
            if let index = devices.firstIndex(where: { $0.keyHash == updated.keyHash }) { devices[index] = updated }
        } catch {
            lastError = Self.describe(error)
        }
    }

    func unpair(_ device: LocalDevice) async {
        do {
            try await client.unpairDevice(device.keyHash)
            devices.removeAll { $0.keyHash == device.keyHash }
        } catch {
            lastError = Self.describe(error)
        }
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalTierError)?.message ?? error.localizedDescription
    }
}
